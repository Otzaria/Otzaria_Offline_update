import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:library_manager/library_manager.dart';
import 'package:library_manager/src/services/atomic_file.dart' as atomic;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

import 'support/biographies_fixture.dart';
import 'support/failing_writes.dart';

/// צד ההורדה של הקבצים הנלווים: אותם שלושה מאגרים ואותם כללי בחירת נכס
/// שאוצריא משתמשת בהם, רק שהיעד הוא המראה ולא ההתקנה.
void main() {
  late Directory tempDir;
  late String destDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('companions-mirror-');
    destDir = p.join(tempDir.path, 'companions');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Uint8List bodyOf(String name, [String revision = '']) =>
      name == 'biographies-app.json.gz'
      ? biographyBundle(revision.isEmpty ? 'v0.5.0' : revision)
      : Uint8List.fromList(utf8.encode('payload:$name$revision'));

  Map<String, dynamic> assetJson(
    String name,
    String url, [
    String revision = '',
  ]) => {
    'name': name,
    'browser_download_url': url,
    'size': bodyOf(name, revision).length,
    'id': name.hashCode.abs(),
    'updated_at': '2026-08-01T00:00:00Z',
    'digest': 'sha256:${sha256.convert(bodyOf(name, revision))}',
  };

  /// שרת מדומה לשלושת ה-APIs ולנכסים עצמם. [omit] מסלק נכס מסוים כדי לדמות
  /// release חסר.
  ({CompanionAssetsMirror mirror, List<String> fetched}) buildMirror({
    Set<String> omit = const {},
    DownloadScheduler? scheduler,
    Future<void> Function(String assetName)? beforeAsset,
    String biographiesTag = 'v0.5.0',
    String? bundleTag,
    bool missingBioDigest = false,
    BiographyMapFixture links = const BiographyMapFixture(),
    bool noLinks = false,
    bool shortMap = false,
    String dictionaryTag = 'dict-v7',
    String dictionaryRevision = '',
    String talmudTag = 'lib-v9',
    String talmudRevision = '',
    bool dictionaryV2 = false,
    bool apiDown = false,
    Set<String> apiDownFor = const {},
  }) {
    final fetched = <String>[];
    final client = MockClient.streaming((request, _) async {
      final url = request.url.toString();
      Uint8List body;

      if (apiDown && url.contains('api.github.com')) {
        return http.StreamedResponse(const Stream.empty(), 403);
      }
      if (apiDownFor.any((repo) => url.contains('/repos/Otzaria/$repo/'))) {
        return http.StreamedResponse(const Stream.empty(), 403);
      }
      final mapData = links.response(request.url);
      if (mapData != null) {
        if (noLinks) return http.StreamedResponse(const Stream.empty(), 503);
        if (request.url == links.raw) {
          fetched.add('author_biographies.json');
          await beforeAsset?.call('author_biographies.json');
          // Raw GitHub can retain the compressed transfer length after dart:io
          // decodes the body. Git's blob identifies the uncompressed bytes.
          return http.StreamedResponse(
            Stream.value(shortMap ? mapData.sublist(1) : mapData),
            200,
            contentLength: mapData.length ~/ 2,
            headers: {'content-encoding': 'gzip'},
          );
        }
        body = mapData;
      } else if (request.url.path ==
          '/repos/Otzaria/otzaria-library/releases') {
        body = Uint8List.fromList(utf8.encode('[]'));
      } else if (url.endsWith(
        '/repos/Otzaria/otzaria-library/releases/latest',
      )) {
        body = Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'tag_name': talmudTag,
              'assets': [
                if (!omit.contains('talmud'))
                  assetJson(
                    'talmud_bavli_latest.tar.zst',
                    'https://x/talmud_bavli_latest.tar.zst',
                    talmudRevision,
                  ),
              ],
            }),
          ),
        );
      } else if (url.contains('/repos/Otzaria/otzar-HB_catalog/')) {
        body = Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'tag_name': 'cat-v3',
              'assets': [
                assetJson(
                  'otzar-HB_catalog.db.zst',
                  'https://x/otzar-HB_catalog.db.zst',
                ),
                assetJson('version.txt', 'https://x/version.txt'),
              ],
            }),
          ),
        );
      } else if (url ==
          'https://api.github.com/repos/Otzaria/toldot-gedolei-yisrael/releases/latest') {
        final gzipAsset = assetJson(
          'biographies-app.json.gz',
          'https://x/biographies-app.json.gz',
          bundleTag ?? biographiesTag,
        );
        if (missingBioDigest) gzipAsset.remove('digest');
        body = Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'tag_name': biographiesTag,
              'assets': [
                assetJson('biographies.json', 'https://x/biographies.json'),
                if (!omit.contains('biographies')) gzipAsset,
              ],
            }),
          ),
        );
      } else if (url.contains('/repos/Otzaria/SeforimMagicIndexer/')) {
        body = Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'tag_name': dictionaryTag,
              'assets': [
                assetJson(
                  'lexical.db',
                  'https://x/lexical.db',
                  dictionaryRevision,
                ),
                if (dictionaryV2)
                  assetJson('lexical-v2.db', 'https://x/lexical-v2.db'),
              ],
            }),
          ),
        );
      } else {
        final name = url.split('/').last;
        fetched.add(name);
        if (beforeAsset != null) await beforeAsset(name);
        body = name == 'version.txt'
            ? Uint8List.fromList(utf8.encode('55'))
            : bodyOf(name, switch (name) {
                'lexical.db' => dictionaryRevision,
                'biographies-app.json.gz' => bundleTag ?? biographiesTag,
                'talmud_bavli_latest.tar.zst' => talmudRevision,
                _ => '',
              });
      }

      return http.StreamedResponse(
        Stream.value(body),
        200,
        contentLength: body.length,
      );
    });

    return (
      mirror: CompanionAssetsMirror(httpClient: client, scheduler: scheduler),
      fetched: fetched,
    );
  }

  test('מילון v2 מועדף ונשמר בשם המקומי שאוצריא קוראת', () async {
    final legacy = buildMirror();
    addTearDown(legacy.mirror.dispose);
    await legacy.mirror.sync(destDir: destDir);
    final built = buildMirror(dictionaryV2: true);
    addTearDown(built.mirror.dispose);
    final manifest = await built.mirror.sync(destDir: destDir);
    expect(built.fetched, contains('lexical-v2.db'));
    expect(built.fetched, isNot(contains('lexical.db')));
    expect(
      await File(p.join(destDir, 'lexical.db')).readAsBytes(),
      bodyOf('lexical-v2.db'),
    );
    expect(
      manifest.entries[CompanionAsset.dictionary]!.sha256,
      sha256.convert(bodyOf('lexical-v2.db')).toString(),
    );
  });

  test('נלווה פגום באותו גודל מזוהה בהורדה הבאה ומתוקן מקצה לקצה', () async {
    final built = buildMirror();
    addTearDown(built.mirror.dispose);
    final original = await built.mirror.sync(destDir: destDir);
    final manifestFile = File(
      p.join(destDir, CompanionMirrorManifest.fileName),
    );
    final dictionary = original.entries[CompanionAsset.dictionary]!;
    Future<void> dictionaryOnly() => manifestFile.writeAsString(
      jsonEncode(
        CompanionMirrorManifest(
          entries: {CompanionAsset.dictionary: dictionary},
        ).toJson(),
      ),
    );
    await dictionaryOnly();
    final source = File(p.join(destDir, dictionary.fileName));
    await source.writeAsBytes(List.filled(dictionary.size, 0));
    final dbPath = p.join(tempDir.path, 'library', 'seforim.db');
    await Directory(p.dirname(dbPath)).create();
    final failed = await const CompanionAssetsInstaller().install(
      mirrorDir: destDir,
      dbPath: dbPath,
    );
    expect(
      failed.outcomes[CompanionAsset.dictionary],
      CompanionInstallOutcome.failed,
    );
    await manifestFile.writeAsString(jsonEncode(original.toJson()));
    expect(await built.mirror.peekPending(destDir: destDir), {
      CompanionAsset.dictionary,
    });
    built.fetched.clear();
    await built.mirror.sync(destDir: destDir);
    expect(built.fetched.where((name) => !name.startsWith('releases')), [
      'lexical.db',
    ]);
    expect(await source.readAsBytes(), bodyOf('lexical.db'));
    expect(await built.mirror.peekPending(destDir: destDir), isEmpty);
    await dictionaryOnly();
    final installed = await const CompanionAssetsInstaller().install(
      mirrorDir: destDir,
      dbPath: dbPath,
    );
    expect(
      installed.outcomes[CompanionAsset.dictionary],
      CompanionInstallOutcome.installed,
    );
    expect(
      await File(p.join(p.dirname(dbPath), 'lexical.db')).readAsBytes(),
      bodyOf('lexical.db'),
    );
  });

  test('הפריטים יורדים ונרשמים ב-companions.json', () async {
    final built = buildMirror();
    addTearDown(built.mirror.dispose);

    final manifest = await built.mirror.sync(destDir: destDir);

    expect(manifest.entries.keys, containsAll(CompanionAsset.values));
    expect(
      built.fetched,
      containsAll(<String>[
        'talmud_bavli_latest.tar.zst',
        'otzar-HB_catalog.db.zst',
        'lexical.db',
        'biographies-app.json.gz',
      ]),
    );
    for (final entry in manifest.entries.values) {
      expect(File(p.join(destDir, entry.fileName)).existsSync(), isTrue);
    }

    // הגרסה של הקטלוג נקראת מ-`version.txt`, כמו ב-ExternalCatalogRepository.
    expect(manifest.entries[CompanionAsset.catalog]!.version, 55);
    expect(manifest.entries[CompanionAsset.dictionary]!.tag, 'dict-v7');
    expect(manifest.entries[CompanionAsset.talmud]!.tag, 'lib-v9');

    final reloaded = await CompanionMirrorManifest.load(destDir);
    expect(reloaded!.entries.length, 5);
    expect(
      Directory(destDir).listSync().map((e) => p.basename(e.path)),
      isNot(contains(endsWith('.tmp'))),
    );
  });

  test(
    'ביוגרפיות יורדות רק כנכס האפליקציה ושומרות על הגרסה הקודמת בכשל',
    () async {
      final first = buildMirror();
      addTearDown(first.mirror.dispose);
      final original = await first.mirror.sync(destDir: destDir);
      final entry = original.entries[CompanionAsset.biographies]!;
      final file = File(p.join(destDir, entry.fileName));
      final before = await file.readAsBytes();
      expect(entry.tag, 'v0.5.0');
      expect(entry.sha256, sha256.convert(before).toString());
      expect(before, biographyBundle('v0.5.0'));
      expect(first.fetched, isNot(contains('biographies.json')));

      for (final broken in [
        buildMirror(apiDownFor: {'toldot-gedolei-yisrael'}),
        buildMirror(omit: {'biographies'}),
        buildMirror(biographiesTag: 'v0.6.0', missingBioDigest: true),
        buildMirror(biographiesTag: 'v0.6.0', bundleTag: 'v0.4.1'),
      ]) {
        addTearDown(broken.mirror.dispose);
        final kept = await broken.mirror.sync(destDir: destDir);
        expect(
          kept.entries[CompanionAsset.biographies]!.toJson(),
          entry.toJson(),
        );
        expect(await file.readAsBytes(), before);
        expect(kept.entries.keys, containsAll(CompanionAsset.values));
      }

      final next = buildMirror(biographiesTag: 'v0.6.0');
      addTearDown(next.mirror.dispose);
      expect(await next.mirror.peekPending(destDir: destDir), {
        CompanionAsset.biographies,
      });
      expect(next.fetched, isNot(contains('biographies-app.json.gz')));
      final refreshed = await next.mirror.sync(destDir: destDir);
      final newer = refreshed.entries[CompanionAsset.biographies]!;
      expect(newer.tag, 'v0.6.0');
      expect(
        await File(p.join(destDir, newer.fileName)).readAsBytes(),
        biographyBundle('v0.6.0'),
      );
      expect(await next.mirror.peekPending(destDir: destDir), isEmpty);
    },
  );

  test(
    'retires only inactive biography payloads after manifest commit',
    () async {
      final first = buildMirror();
      addTearDown(first.mirror.dispose);
      final initial = await first.mirror.sync(destDir: destDir);
      final previous = [
        initial.entries[CompanionAsset.biographies]!.fileName,
        initial.entries[CompanionAsset.biographyLinks]!.fileName,
      ];
      final unrelated = File(
        p.join(destDir, 'author-biographies-personal.json'),
      );
      await unrelated.writeAsString('personal');
      final next = buildMirror(
        biographiesTag: 'v0.6.0',
        links: const BiographyMapFixture(revision: 2),
      );
      addTearDown(next.mirror.dispose);
      final tempPath = atomic.atomicTempPathFor;
      atomic.atomicTempPathFor = (path) =>
          p.basename(path) == CompanionMirrorManifest.fileName
          ? p.join(destDir, 'missing', 'manifest.tmp')
          : tempPath(path);
      try {
        await expectLater(
          next.mirror.sync(destDir: destDir),
          throwsA(isA<FileSystemException>()),
        );
      } finally {
        atomic.atomicTempPathFor = tempPath;
      }
      final unpublished = File(
        p.join(
          destDir,
          'biographies-${sha256.convert(biographyBundle('v0.6.0'))}.json.gz',
        ),
      );
      expect(await unpublished.exists(), isTrue);
      final offline = buildMirror(apiDownFor: {'toldot-gedolei-yisrael'});
      addTearDown(offline.mirror.dispose);
      await offline.mirror.sync(destDir: destDir);
      expect(await unpublished.exists(), isTrue);
      for (final name in previous) {
        expect(await File(p.join(destDir, name)).exists(), isTrue);
      }
      final published = await next.mirror.sync(destDir: destDir);
      for (final name in previous) {
        expect(await File(p.join(destDir, name)).exists(), isFalse);
        expect(
          await File(
            PatchDownloader.resumeSidecarPath(p.join(destDir, name)),
          ).exists(),
          isFalse,
        );
      }
      for (final entry in published.entries.values) {
        expect(await File(p.join(destDir, entry.fileName)).exists(), isTrue);
      }
      expect(await unrelated.readAsString(), 'personal');
    },
  );

  test(
    'overlapping synchronizations cannot retire another publisher’s files',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final active = buildMirror(
        beforeAsset: (name) async {
          if (name == 'biographies-app.json.gz') {
            entered.complete();
            await release.future;
          }
        },
      );
      final competing = buildMirror(biographiesTag: 'v0.6.0');
      addTearDown(active.mirror.dispose);
      addTearDown(competing.mirror.dispose);
      final syncing = active.mirror.sync(destDir: destDir);
      await entered.future;
      try {
        await expectLater(
          competing.mirror.sync(destDir: destDir),
          throwsA(isA<PatchDownloadException>()),
        );
      } finally {
        release.complete();
        await syncing;
      }
      expect(
        (await CompanionMirrorManifest.load(
          destDir,
        ))!.entries[CompanionAsset.biographies]!.tag,
        'v0.5.0',
      );
    },
  );

  test('מפת המחברים מתרעננת בנפרד מכרטיסי הביוגרפיה', () async {
    final original = buildMirror();
    addTearDown(original.mirror.dispose);
    final first = await original.mirror.sync(destDir: destDir);
    final old = first.entries[CompanionAsset.biographyLinks]!;
    final previous = File(p.join(destDir, old.fileName));
    expect(previous.readAsBytesSync(), const BiographyMapFixture().bytes);
    final cards = first.entries[CompanionAsset.biographies]!.toJson();
    for (final failing in [
      buildMirror(noLinks: true),
      buildMirror(
        links: const BiographyMapFixture(revision: 2),
        shortMap: true,
      ),
      buildMirror(links: const BiographyMapFixture(revision: 2, invalid: true)),
    ]) {
      addTearDown(failing.mirror.dispose);
      final kept = await failing.mirror.sync(destDir: destDir);
      expect(
        kept.entries[CompanionAsset.biographyLinks]!.toJson(),
        old.toJson(),
      );
      expect(previous.readAsBytesSync(), const BiographyMapFixture().bytes);
      expect(kept.entries[CompanionAsset.biographies]!.toJson(), cards);
    }
    const revised = BiographyMapFixture(revision: 3);
    final next = buildMirror(links: revised);
    addTearDown(next.mirror.dispose);
    expect(await next.mirror.peekPending(destDir: destDir), {
      CompanionAsset.biographyLinks,
    });
    expect(next.fetched, isNot(contains('author_biographies.json')));
    final manifest = await next.mirror.sync(destDir: destDir);
    final replacement = manifest.entries[CompanionAsset.biographyLinks]!;
    expect(
      replacement.previousBlobSha1,
      const BiographyMapFixture(revision: 2).blob,
    );
    expect(
      File(p.join(destDir, replacement.fileName)).readAsBytesSync(),
      revised.bytes,
    );
    expect(replacement.sha256, sha256.convert(revised.bytes).toString());
    expect(next.fetched, isNot(contains('biographies-app.json.gz')));
    expect(manifest.entries[CompanionAsset.biographies]!.toJson(), cards);
  });

  test('נכס חסר ב-release אינו מפיל את השאר', () async {
    final built = buildMirror(omit: {'talmud'});
    addTearDown(built.mirror.dispose);
    final warnings = <String>[];

    final manifest = await built.mirror.sync(
      destDir: destDir,
      onWarning: (name, _) => warnings.add(name),
    );

    expect(manifest.entries.containsKey(CompanionAsset.talmud), isFalse);
    expect(
      manifest.entries.keys,
      containsAll([CompanionAsset.catalog, CompanionAsset.dictionary]),
    );
    expect(warnings, isNotEmpty);
  });

  test('סנכרון חוזר שנכשל אינו מוחק מהמניפסט פריט שכבר במראה', () async {
    final first = buildMirror();
    addTearDown(first.mirror.dispose);
    await first.mirror.sync(destDir: destDir);

    // אותה מראה, הפעם בלי נכס התלמוד ב-release — הקובץ עצמו עדיין שם.
    final second = buildMirror(omit: {'talmud'});
    addTearDown(second.mirror.dispose);
    final manifest = await second.mirror.sync(destDir: destDir);

    final talmud = manifest.entries[CompanionAsset.talmud];
    expect(talmud, isNotNull, reason: 'רשומת התלמוד נדרסה במקום להישמר');
    expect(talmud!.tag, 'lib-v9');
    expect(File(p.join(destDir, talmud.fileName)).existsSync(), isTrue);

    final reloaded = await CompanionMirrorManifest.load(destDir);
    expect(reloaded!.entries.length, 5);
  });

  test('רשומה קודמת שקובצה נעלם מהמראה אינה נשמרת', () async {
    final first = buildMirror();
    addTearDown(first.mirror.dispose);
    final before = await first.mirror.sync(destDir: destDir);
    File(
      p.join(destDir, before.entries[CompanionAsset.talmud]!.fileName),
    ).deleteSync();

    final second = buildMirror(omit: {'talmud'});
    addTearDown(second.mirror.dispose);
    final manifest = await second.mirror.sync(destDir: destDir);

    expect(manifest.entries.containsKey(CompanionAsset.talmud), isFalse);
  });

  // שלושת הפריטים אינם תלויים זה בזה; התלמוד לבדו הוא ~450MB, ובטור השניים
  // האחרים המתינו לו בלי סיבה.
  test('שלושת הפריטים יורדים בו-זמנית', () async {
    // מחסום: כל פריט ממתין עד ששלושה נמצאים בו-זמנית. בהורדה טורית
    // הראשון נתקע עד סוף הזמן הקצוב והשיא נשאר 1.
    final barrier = Completer<void>();
    var inFlight = 0;
    var peak = 0;
    final built = buildMirror(
      beforeAsset: (name) async {
        if (name == 'version.txt') return;
        inFlight++;
        if (inFlight > peak) peak = inFlight;
        if (inFlight >= 3 && !barrier.isCompleted) barrier.complete();
        await barrier.future.timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
        inFlight--;
      },
    );
    addTearDown(built.mirror.dispose);

    await built.mirror.sync(destDir: destDir);
    expect(peak, 3);
  });

  test('מילון שסיים יורד מהשלב בזמן שהתלמוד והקטלוג עדיין יורדים', () async {
    final releaseOthers = Completer<void>();
    final dictionaryFinished = Completer<void>();
    final strings = AppL10n.strings.libraryDomain;
    final stages = <String?>[];
    var dictionaryStarted = false;
    final built = buildMirror(
      beforeAsset: (name) async {
        if (name != 'lexical.db' && name != 'version.txt') {
          await releaseOthers.future;
        }
      },
    );
    addTearDown(built.mirror.dispose);
    final sync = built.mirror.sync(
      destDir: destDir,
      onStage: (stage) {
        stages.add(stage);
        if (stage?.contains(
              strings.companionDownloading(strings.companionDictionaryName),
            ) ??
            false) {
          dictionaryStarted = true;
        } else if (dictionaryStarted &&
            (stage?.contains(strings.companionTalmudName) ?? false) &&
            !dictionaryFinished.isCompleted) {
          dictionaryFinished.complete();
        }
      },
    );
    try {
      await dictionaryFinished.future.timeout(const Duration(seconds: 20));
      expect(stages.last, contains(strings.companionTalmudName));
      expect(stages.last, isNot(contains(strings.companionDictionaryName)));
    } finally {
      releaseOthers.complete();
      await sync;
    }
    expect(stages.last, isNull);
  });

  test('כשל בכל בדיקות הנלווים מנקה את שורת ההתקדמות', () async {
    final stages = <String?>[];
    final built = buildMirror(apiDown: true);
    addTearDown(built.mirror.dispose);
    await built.mirror.sync(destDir: destDir, onStage: stages.add);
    expect(stages.whereType<String>(), isNotEmpty);
    expect(stages.last, isNull);
  });

  test('דיסק מלא באמצע הורדת נלווה עוצר את הבאים אחריו, שומר את שהושלמו '
      'ונזרק כ-StorageFullException', () async {
    final warnings = <String>[];
    final built = buildMirror(scheduler: DownloadScheduler(maxConcurrent: 1));
    addTearDown(built.mirror.dispose);
    Object? thrown;

    await runWithFailingRandomWrites(() async {
      try {
        await built.mirror.sync(
          destDir: destDir,
          onWarning: (name, _) => warnings.add(name),
        );
      } catch (error) {
        thrown = error;
      }
    }, matches: (path) => p.basename(path) == 'otzar-HB_catalog.db.zst');

    expect(thrown, isA<StorageFullException>(), reason: '$thrown');
    expect(built.fetched, isNot(contains('lexical.db')));
    expect(warnings, isEmpty);
    final manifest = (await CompanionMirrorManifest.load(destDir))!;
    expect(manifest.entries.keys, {CompanionAsset.talmud});
  });

  test('כונן פגום באמצע הורדת נלווה הוא כשל (StorageCorruptException), לא '
      'אזהרה, ומה שהושלם נשמר', () async {
    final warnings = <String>[];
    final built = buildMirror(scheduler: DownloadScheduler(maxConcurrent: 1));
    addTearDown(built.mirror.dispose);
    Object? thrown;

    await runWithFailingRandomWrites(
      () async {
        try {
          await built.mirror.sync(
            destDir: destDir,
            onWarning: (name, _) => warnings.add(name),
          );
        } catch (error) {
          thrown = error;
        }
      },
      matches: (path) => p.basename(path) == 'otzar-HB_catalog.db.zst',
      errno: Platform.isWindows ? 1392 : 5,
    );

    expect(thrown, isA<StorageCorruptException>(), reason: '$thrown');
    expect(built.fetched, isNot(contains('lexical.db')));
    expect(warnings, isEmpty);
    final manifest = (await CompanionMirrorManifest.load(destDir))!;
    expect(manifest.entries.keys, {CompanionAsset.talmud});
  });

  test('דיסק מלא בנכס הראשון משאיר ב-manifest את הנכסים הישנים השלמים שלא '
      'התחילו', () async {
    final first = buildMirror();
    addTearDown(first.mirror.dispose);
    await first.mirror.sync(destDir: destDir);
    final built = buildMirror(
      talmudTag: 'lib-v10',
      // A changed tag with identical bytes is a verified cache hit. Change the
      // payload too so this test reaches the write whose failure it injects.
      talmudRevision: ':v10',
      scheduler: DownloadScheduler(maxConcurrent: 1),
    );
    addTearDown(built.mirror.dispose);
    Object? thrown;

    await runWithFailingRandomWrites(
      () async {
        try {
          await built.mirror.sync(destDir: destDir);
        } catch (error) {
          thrown = error;
        }
      },
      matches: (path) => p.basename(path) == 'talmud_bavli_latest.tar.zst.new',
    );

    expect(thrown, isA<StorageFullException>(), reason: '$thrown');
    final manifest = (await CompanionMirrorManifest.load(destDir))!;
    expect(
      manifest.entries.keys,
      containsAll([CompanionAsset.catalog, CompanionAsset.dictionary]),
    );
    expect(manifest.entries[CompanionAsset.talmud]!.tag, 'lib-v9');
    expect(
      await File(p.join(destDir, 'talmud_bavli_latest.tar.zst')).readAsBytes(),
      bodyOf('talmud_bavli_latest.tar.zst'),
    );
    expect(
      File(p.join(destDir, 'talmud_bavli_latest.tar.zst.new')).existsSync(),
      isFalse,
    );
  });

  test('תקרת החיבורים המשותפת נשמרת גם כשהיא נמוכה משלושה', () async {
    var inFlight = 0;
    var peak = 0;
    final built = buildMirror(
      scheduler: DownloadScheduler(maxConcurrent: 1),
      beforeAsset: (name) async {
        inFlight++;
        if (inFlight > peak) peak = inFlight;
        await Future<void>.delayed(Duration.zero);
        inFlight--;
      },
    );
    addTearDown(built.mirror.dispose);

    await built.mirror.sync(destDir: destDir);
    expect(peak, 1);
  });

  test('מד הבייטים מסכם את שלושת הפריטים ואינו צונח ביניהם', () async {
    final received = <int>[];
    final built = buildMirror();
    addTearDown(built.mirror.dispose);

    await built.mirror.sync(
      destDir: destDir,
      onBytesProgress: (downloaded, _) => received.add(downloaded),
    );

    expect(received, isNotEmpty);
    for (var i = 1; i < received.length; i++) {
      expect(received[i], greaterThanOrEqualTo(received[i - 1]));
    }
  });

  test('היעד ידוע כבר בדיווח הראשון, לפני שבייט כלשהו עבר', () async {
    final totals = <int?>[];
    var firstReceived = -1;
    final built = buildMirror();
    addTearDown(built.mirror.dispose);

    await built.mirror.sync(
      destDir: destDir,
      onBytesProgress: (downloaded, total) {
        if (totals.isEmpty) firstReceived = downloaded;
        totals.add(total);
      },
    );

    // בלי זה הקורא נשאר בלי יעד עד שכל שלושת הפריטים התחילו לרדת, ומד
    // ההתקדמות מדד עד אז בסרגל אחר לגמרי.
    expect(firstReceived, 0);
    expect(totals.first, isNotNull);
    expect(totals.any((t) => t == null), isFalse);
    // ויעד שאינו זז: קפיצה בו היא בדיוק מה שהפך את האחוזים ללא אמינים.
    expect(totals.toSet(), hasLength(1));
  });

  test('קובץ נלווה שכבר על הכונן אינו נספר במד', () async {
    final first = buildMirror();
    addTearDown(first.mirror.dispose);
    await first.mirror.sync(destDir: destDir);

    // ריצה שנייה: שלושת הקבצים כבר שם, ולכן אין מה להוריד ואין מה להציג.
    var lastReceived = -1;
    int? lastTotal;
    final again = buildMirror();
    addTearDown(again.mirror.dispose);
    await again.mirror.sync(
      destDir: destDir,
      onBytesProgress: (downloaded, total) {
        lastReceived = downloaded;
        lastTotal = total;
      },
    );

    expect(lastReceived, 0);
    expect(lastTotal, 0);
  });

  // התלמוד פורסם מחדש בתג חדש ובתוכן זהה — וירדו שוב 472MB לחינם.
  test('נלווה שפורסם מחדש בתג חדש ובאותו sha256 אינו יורד שוב', () async {
    final first = buildMirror();
    addTearDown(first.mirror.dispose);
    await first.mirror.sync(destDir: destDir);

    final retagged = buildMirror(talmudTag: 'lib-v10');
    addTearDown(retagged.mirror.dispose);
    expect(await retagged.mirror.peekPending(destDir: destDir), isEmpty);
    final manifest = await retagged.mirror.sync(destDir: destDir);

    expect(retagged.fetched, isNot(contains('talmud_bavli_latest.tar.zst')));
    expect(manifest.entries[CompanionAsset.talmud]!.tag, 'lib-v10');
    expect(
      await File(p.join(destDir, 'talmud_bavli_latest.tar.zst')).readAsBytes(),
      bodyOf('talmud_bavli_latest.tar.zst'),
    );
  });

  test(
    'נלווה שהוחלף בשרת ונפל באמצע ההורדה משאיר את העותק הקודם שלם',
    () async {
      final first = buildMirror();
      addTearDown(first.mirror.dispose);
      await first.mirror.sync(destDir: destDir);
      final dictPath = p.join(destDir, 'lexical.db');
      final before = await File(dictPath).readAsBytes();

      final replaced = buildMirror(
        dictionaryRevision: 'B',
        beforeAsset: (name) async {
          if (name == 'lexical.db') throw const SocketException('drop');
        },
      );
      addTearDown(replaced.mirror.dispose);
      await replaced.mirror.sync(destDir: destDir, onWarning: (_, _) {});

      expect(await File(dictPath).readAsBytes(), before);
    },
  );

  test('נלווה שהוחלף בשרת מחליף את העותק הישן רק אחרי הורדה מוצלחת', () async {
    final first = buildMirror();
    addTearDown(first.mirror.dispose);
    await first.mirror.sync(destDir: destDir);

    final replaced = buildMirror(dictionaryRevision: 'B');
    addTearDown(replaced.mirror.dispose);
    await replaced.mirror.sync(destDir: destDir);

    expect(
      await File(p.join(destDir, 'lexical.db')).readAsBytes(),
      bodyOf('lexical.db', 'B'),
    );
    expect(File(p.join(destDir, 'lexical.db.new')).existsSync(), isFalse);
    expect(
      File(p.join(destDir, 'lexical.db.new.resume')).existsSync(),
      isFalse,
    );
  });

  group('הורדה לקובץ .new של נלווה שהוחלף', () {
    Future<void> syncFirst() async {
      final first = buildMirror();
      addTearDown(first.mirror.dispose);
      await first.mirror.sync(destDir: destDir);
    }

    String dictPath() => p.join(destDir, 'lexical.db');
    String stagedPath() => p.join(destDir, 'lexical.db.new');

    test(
      'ביטול באמצע ההורדה משאיר את העותק הקודם ואינו מפיל את הבאה',
      () async {
        await syncFirst();
        final before = await File(dictPath()).readAsBytes();

        var cancelled = false;
        final interrupted = buildMirror(
          dictionaryRevision: 'B',
          beforeAsset: (name) async {
            if (name == 'lexical.db') cancelled = true;
          },
        );
        addTearDown(interrupted.mirror.dispose);
        await expectLater(
          interrupted.mirror.sync(
            destDir: destDir,
            isCancelled: () => cancelled,
          ),
          throwsA(isA<PatchDownloadCancelled>()),
        );
        expect(await File(dictPath()).readAsBytes(), before);

        final resumed = buildMirror(dictionaryRevision: 'B');
        addTearDown(resumed.mirror.dispose);
        await resumed.mirror.sync(destDir: destDir);

        expect(await File(dictPath()).readAsBytes(), bodyOf('lexical.db', 'B'));
        expect(File(stagedPath()).existsSync(), isFalse);
        expect(File('${stagedPath()}.resume').existsSync(), isFalse);
      },
    );

    test('שארית .new מזהות קודמת אינה נתפרת להורדה החדשה', () async {
      await syncFirst();
      await File(
        stagedPath(),
      ).writeAsBytes(utf8.encode('stale-leftover-' * 40));
      await File('${stagedPath()}.resume').writeAsString('not-a-real-sidecar');

      final replaced = buildMirror(dictionaryRevision: 'C');
      addTearDown(replaced.mirror.dispose);
      await replaced.mirror.sync(destDir: destDir);

      expect(await File(dictPath()).readAsBytes(), bodyOf('lexical.db', 'C'));
      expect(File(stagedPath()).existsSync(), isFalse);
      expect(File('${stagedPath()}.resume').existsSync(), isFalse);
    });

    test('.new שכבר מחזיק את התוכן החדש מאומץ בלי הורדה נוספת', () async {
      await syncFirst();
      await File(stagedPath()).writeAsBytes(bodyOf('lexical.db', 'B'));

      final replaced = buildMirror(dictionaryRevision: 'B');
      addTearDown(replaced.mirror.dispose);
      await replaced.mirror.sync(destDir: destDir);

      expect(replaced.fetched, isNot(contains('lexical.db')));
      expect(await File(dictPath()).readAsBytes(), bodyOf('lexical.db', 'B'));
      expect(File(stagedPath()).existsSync(), isFalse);
    });
  });

  test('מילון שפורסם מחדש בתג חדש ובאותו sha256 אינו ממתין', () async {
    final first = buildMirror();
    addTearDown(first.mirror.dispose);
    await first.mirror.sync(destDir: destDir);

    final retagged = buildMirror(dictionaryTag: 'dict-v8');
    addTearDown(retagged.mirror.dispose);
    expect(await retagged.mirror.peekPending(destDir: destDir), isEmpty);
    final manifest = await retagged.mirror.sync(destDir: destDir);

    expect(retagged.fetched, isNot(contains('lexical.db')));
    expect(manifest.entries[CompanionAsset.dictionary]!.tag, 'dict-v8');
  });

  // issue #33: הנלווים מתעדכנים בלי קשר למסד, ובלי בדיקה קלה משלהם כונן
  // שלא קיבל אותם פעם אחת לא הציע את ההורדה שמביאה אותם לעולם.
  group('peekPending — הבדיקה הקלה של הנלווים', () {
    test('מראה ריקה: כל הנלווים ממתינים, ואף נכס אינו יורד', () async {
      final built = buildMirror();
      addTearDown(built.mirror.dispose);

      final pending = await built.mirror.peekPending(destDir: destDir);

      expect(pending, CompanionAsset.values.toSet());
      // `version.txt` הוא מטא־דאטה של הקטלוג; שום נכס של ממש לא ירד.
      expect(built.fetched, ['version.txt']);
    });

    test('אחרי הורדה מלאה אין מה להביא', () async {
      final built = buildMirror();
      addTearDown(built.mirror.dispose);
      await built.mirror.sync(destDir: destDir);

      expect(await built.mirror.peekPending(destDir: destDir), isEmpty);
    });

    test('גרסה חדשה של נלווה אחד — רק הוא ממתין', () async {
      final first = buildMirror();
      addTearDown(first.mirror.dispose);
      await first.mirror.sync(destDir: destDir);

      final second = buildMirror(
        dictionaryTag: 'dict-v8',
        dictionaryRevision: 'v8',
      );
      addTearDown(second.mirror.dispose);

      expect(await second.mirror.peekPending(destDir: destDir), {
        CompanionAsset.dictionary,
      });
    });

    test('קובץ שנעלם מהכונן ממתין, גם כשהרשומה עוד במניפסט', () async {
      final built = buildMirror();
      addTearDown(built.mirror.dispose);
      final manifest = await built.mirror.sync(destDir: destDir);
      File(
        p.join(destDir, manifest.entries[CompanionAsset.talmud]!.fileName),
      ).deleteSync();

      expect(await built.mirror.peekPending(destDir: destDir), {
        CompanionAsset.talmud,
      });
    });

    test('נכס שאינו ב-release אינו נספר, והשאר כן', () async {
      final built = buildMirror(omit: {'talmud'});
      addTearDown(built.mirror.dispose);

      expect(await built.mirror.peekPending(destDir: destDir), {
        CompanionAsset.catalog,
        CompanionAsset.dictionary,
        CompanionAsset.biographies,
        CompanionAsset.biographyLinks,
      });
    });

    test(
      'כשל רשת בבדיקת נלווה אחד נספר כממתין, והממתינים האמיתיים נשמרים',
      () async {
        final first = buildMirror();
        addTearDown(first.mirror.dispose);
        final manifest = await first.mirror.sync(destDir: destDir);
        File(
          p.join(destDir, manifest.entries[CompanionAsset.talmud]!.fileName),
        ).deleteSync();

        final built = buildMirror(apiDownFor: {'SeforimMagicIndexer'});
        addTearDown(built.mirror.dispose);

        expect(await built.mirror.peekPending(destDir: destDir), {
          CompanionAsset.talmud,
          CompanionAsset.dictionary,
        });
      },
    );

    test('כשל רשת בבדיקת נלווה אחד אינו מוכיח שאין מה להוריד', () async {
      final first = buildMirror();
      addTearDown(first.mirror.dispose);
      await first.mirror.sync(destDir: destDir);

      final built = buildMirror(apiDownFor: {'otzaria-library'});
      addTearDown(built.mirror.dispose);

      expect(await built.mirror.peekPending(destDir: destDir), {
        CompanionAsset.talmud,
        CompanionAsset.biographyLinks,
      });
    });

    test('כשל של כל המקורות נזרק — "אין רשת" אינו "אין מה להוריד"', () async {
      final built = buildMirror(apiDown: true);
      addTearDown(built.mirror.dispose);

      await expectLater(
        built.mirror.peekPending(destDir: destDir),
        throwsA(anything),
      );
    });
  });
}
