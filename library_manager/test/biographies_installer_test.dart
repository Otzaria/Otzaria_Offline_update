import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:path/path.dart' as p;

import 'support/biographies_fixture.dart';

void main() {
  const installer = CompanionAssetsInstaller(mirrorReadOnly: true);
  const asset = CompanionAsset.biographies;
  const tag = 'v0.5.0';
  late Directory root;
  late Directory mirror;
  late Directory app;
  late String db;
  late File installed;
  late File marker;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('offline-biographies-');
    mirror = await Directory(p.join(root.path, 'drive')).create();
    app = await Directory(p.join(root.path, 'user-data')).create();
    db = p.join(root.path, 'custom-library', 'seforim.db');
    await File(db).create(recursive: true);
    installed = File(p.join(app.path, 'biographies-app.json.gz'));
    marker = File('${installed.path}.version');
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> writeMirror(List<int> bytes, {String? digest}) async {
    final hash = digest ?? sha256.convert(bytes).toString();
    final entry = CompanionMirrorEntry(
      fileName: 'biographies-$hash.json.gz',
      size: bytes.length,
      tag: tag,
      sha256: hash,
    );
    await File(p.join(mirror.path, entry.fileName)).writeAsBytes(bytes);
    await File(
      p.join(mirror.path, CompanionMirrorManifest.fileName),
    ).writeAsString(
      jsonEncode(CompanionMirrorManifest(entries: {asset: entry}).toJson()),
    );
  }

  Future<CompanionInstallReport> install({
    Map<CompanionAsset, String> delivered = const {},
    Future<void> Function()? beforeCommit,
  }) => installer.install(
    mirrorDir: mirror.path,
    dbPath: db,
    dataRoot: app.path,
    delivered: delivered,
    beforeCommit: beforeCommit,
  );

  Future<Set<CompanionAsset>> pending({
    Map<CompanionAsset, String> delivered = const {},
  }) async => (await installer.pendingWork(
    mirrorDir: mirror.path,
    dbPath: db,
    dataRoot: app.path,
    delivered: delivered,
  )).pending;

  test(
    'keeps a newer app bundle even with a stale or missing marker',
    () async {
      await writeMirror(biographyBundle(tag));
      final newest = biographyBundle('v0.10.0');
      await installed.writeAsBytes(newest);
      for (final previous in ['v0.10.0', 'v0.4.1', null]) {
        if (previous == null) {
          await marker.delete();
        } else {
          await marker.writeAsString(previous);
        }
        expect(await pending(), isEmpty);
        expect(
          (await install()).outcomes[asset],
          CompanionInstallOutcome.alreadyUpToDate,
        );
        expect(await installed.readAsBytes(), newest);
      }
    },
  );

  for (final survivingTag in [null, 'v0.4.0']) {
    test(
      'recovers the newer gzip before its app marker ($survivingTag)',
      () async {
        final old = biographyBundle('v0.4.0');
        final newer = biographyBundle('v0.10.0');
        await writeMirror(biographyBundle(tag));
        final journal = await Directory(
          '${installed.path}.offline-backup',
        ).create();
        await File(
          p.join(journal.path, 'state.json'),
        ).writeAsString('[true,true]');
        await File(p.join(journal.path, '0')).writeAsBytes(old);
        await File(p.join(journal.path, '1')).writeAsString('v0.4.0');
        await installed.writeAsBytes(newer);
        if (survivingTag != null) await marker.writeAsString(survivingTag);
        await install();
        expect(await installed.readAsBytes(), newer);
        expect(await marker.readAsString(), 'v0.10.0');
        expect(await journal.exists(), isFalse);
      },
    );
  }

  test(
    'recovery preserves a newer bundle format with a nonnumeric release',
    () async {
      final bundle = gzip.encode(
        utf8.encode(
          jsonEncode({
            'format': 'biographies-app',
            'version': 2,
            'release': 'next',
          }),
        ),
      );
      await writeMirror(biographyBundle(tag));
      final backup = await Directory(
        '${installed.path}.offline-backup',
      ).create();
      await File(
        p.join(backup.path, 'state.json'),
      ).writeAsString('[true,true]');
      await File(p.join(backup.path, '0')).writeAsBytes(biographyBundle(tag));
      await File(p.join(backup.path, '1')).writeAsString(tag);
      await installed.writeAsBytes(bundle);
      await installed.setLastModified(DateTime.utc(2020));
      await install();
      expect(await installed.readAsBytes(), bundle);
      expect(await marker.readAsString(), 'next');
    },
  );

  test('a stale journal cannot revert a complete newer app update', () async {
    final old = biographyBundle(tag);
    final newer = biographyBundle('v0.10.0');
    await writeMirror(old);
    final journal = await Directory(
      '${installed.path}.offline-backup',
    ).create();
    await File(p.join(journal.path, 'state.json')).writeAsString('[true,true]');
    await File(p.join(journal.path, '0')).writeAsBytes(old);
    await File(p.join(journal.path, '1')).writeAsString(tag);
    await installed.writeAsBytes(newer);
    await marker.writeAsString('v0.10.0');
    await install();
    expect(await installed.readAsBytes(), newer);
    expect(await marker.readAsString(), 'v0.10.0');
    expect(await pending(), isEmpty);
  });

  test(
    'repairs same-tag damage and marker even after an earlier delivery',
    () async {
      final bytes = biographyBundle(tag);
      await writeMirror(bytes);
      final report = await install();
      expect(report.outcomes[asset], CompanionInstallOutcome.installed);
      expect(await pending(delivered: report.delivered), isEmpty);
      await installed.writeAsBytes(List<int>.filled(bytes.length, 0));
      expect(await pending(delivered: report.delivered), {asset});
      expect(
        (await install(delivered: report.delivered)).outcomes[asset],
        CompanionInstallOutcome.installed,
      );
      expect(await installed.readAsBytes(), bytes);
      await marker.writeAsString('v0.4.1');
      expect(await pending(delivered: report.delivered), {asset});
      await install(delivered: report.delivered);
      expect(await marker.readAsString(), tag);
    },
  );

  test(
    'map migration respects newer local aliases and preserves display metadata',
    () async {
      const map = BiographyMapFixture(revision: 2);
      final when = DateTime.parse(map.date);
      final hash = sha256.convert(map.bytes).toString();
      final entry = CompanionMirrorEntry(
        fileName: 'author-biographies-${map.blob}.json',
        size: map.bytes.length,
        sha256: hash,
        version: when.millisecondsSinceEpoch ~/ 1000,
        tag: map.commit,
        previousBlobSha1: const BiographyMapFixture().blob,
      );
      await File(p.join(mirror.path, entry.fileName)).writeAsBytes(map.bytes);
      await File(
        p.join(mirror.path, CompanionMirrorManifest.fileName),
      ).writeAsString(
        jsonEncode(
          CompanionMirrorManifest(
            entries: {CompanionAsset.biographyLinks: entry},
          ).toJson(),
        ),
      );
      final local = File(p.join(app.path, 'author_biographies.json'));
      const legacy = '{"version":1,"authors":{"רש״י":"Q26456"}}';
      await local.writeAsString(legacy);
      await local.setLastModified(when.add(const Duration(days: 1)));
      expect(await pending(), isEmpty);
      await install();
      expect(await local.readAsString(), legacy);
      await local.writeAsBytes(const BiographyMapFixture().bytes);
      final priorDigest = sha256.convert(const BiographyMapFixture().bytes);
      await File(
        '${local.path}.version',
      ).writeAsString('${entry.version}|$priorDigest');
      // Git records commit timestamps with one-second resolution.
      expect(await pending(), {CompanionAsset.biographyLinks});
      await File('${local.path}.version').delete();
      await local.setLastModified(when.add(const Duration(days: 1)));
      expect(await pending(), {CompanionAsset.biographyLinks});
      expect(
        (await install()).outcomes[CompanionAsset.biographyLinks],
        CompanionInstallOutcome.installed,
      );
      expect(await local.readAsBytes(), map.bytes);
      expect(
        await File('${local.path}.version').readAsString(),
        '${entry.version}|$hash',
      );
      expect(await pending(), isEmpty);
      const future = '{"version":3,"authors":{"רש״י":"Q9"}}';
      await local.writeAsString(future);
      await local.setLastModified(when.subtract(const Duration(days: 2)));
      expect(await pending(), isEmpty);
      expect(await local.readAsString(), future);

      // A later app may have already replaced a previously interrupted update.
      final journal = await Directory('${local.path}.offline-backup').create();
      await File(
        p.join(journal.path, 'state.json'),
      ).writeAsString('[true,true]');
      await File(p.join(journal.path, '0')).writeAsBytes(map.bytes);
      await File(
        p.join(journal.path, '1'),
      ).writeAsString('${entry.version}|$hash');
      await install();
      expect(await local.readAsString(), future);
      expect(await pending(), isEmpty);
    },
  );

  test('a bundle with missing integrity metadata is unavailable', () async {
    final old = biographyBundle('v0.4.0');
    await installed.writeAsBytes(old);
    await writeMirror(biographyBundle(tag));
    final manifest = File(
      p.join(mirror.path, CompanionMirrorManifest.fileName),
    );
    final json = jsonDecode(await manifest.readAsString()) as Map;
    (json[asset.name] as Map).remove('sha256');
    await manifest.writeAsString(jsonEncode(json));
    final work = await installer.pendingWork(
      mirrorDir: mirror.path,
      dbPath: db,
      dataRoot: app.path,
    );
    expect(work.unavailable, {asset});
    expect(work.pending, isEmpty);
    expect((await install()).outcomes[asset], CompanionInstallOutcome.failed);
    expect(await installed.readAsBytes(), old);
  });

  test(
    'invalid mirror and interrupted commit preserve the installed pair',
    () async {
      final old = biographyBundle('v0.4.1');
      await installed.writeAsBytes(old);
      await marker.writeAsString('v0.4.1');
      final damaged = List<int>.filled(old.length, 0);
      for (final candidate in [
        (bytes: damaged, hash: sha256.convert(old).toString()),
        (bytes: damaged, hash: sha256.convert(damaged).toString()),
        (bytes: old, hash: sha256.convert(old).toString()),
      ]) {
        await writeMirror(candidate.bytes, digest: candidate.hash);
        expect(
          (await install()).outcomes[asset],
          CompanionInstallOutcome.failed,
        );
        expect(await installed.readAsBytes(), old);
        expect(await marker.readAsString(), 'v0.4.1');
      }
      await writeMirror(biographyBundle(tag));
      await install(
        beforeCommit: () async => throw StateError('Otzaria opened'),
      );
      expect(await installed.readAsBytes(), old);
      expect(await marker.readAsString(), 'v0.4.1');
      expect(
        (await install()).outcomes[asset],
        CompanionInstallOutcome.installed,
      );
    },
  );
}
