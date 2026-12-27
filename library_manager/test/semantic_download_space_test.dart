import 'dart:convert';
import 'dart:io';

import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:test/test.dart';

import 'support/keyed_github.dart';
import 'support/semantic_fixtures.dart';

/// A multi-gigabyte vectors download must ask whether the drive has room
/// before the first write.
void main() {
  const headroom = DiskSpaceProbe.defaultHeadroomBytes;
  const partSize = 500;
  const rotationSize = 64;
  const keysSize = 300;
  const addressesSize = 30;
  const vectorsSize = 2 * partSize + rotationSize + keysSize + addressesSize;
  final partName = keyedPartName(30);
  final tag = libraryTagOf(30);
  late Directory temp;
  late String mirror;
  late KeyedGithub github;
  late Map<String, String> paths;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('semantic-space-test-');
    mirror = p.join(temp.path, 'mirror');
    github = keyedGithub(30);
    paths = await keyedPaths(github, 30);
  });

  tearDown(() async {
    github.client.close();
    await temp.delete(recursive: true);
  });

  final modelBytes = KeyedGithub().model.files.fold<int>(
    0,
    (sum, file) => sum + file.size,
  );

  String urlOf(String name) =>
      '${KeyedGithub.library}/releases/download/'
      '${KeyedGithub.baseTag(30)}/$name';

  /// The manifest and the catalogue, written beside the assets.
  int manifestBytes() =>
      (github.answers[urlOf(keyedManifestName(30))]! as List<int>).length +
      utf8.encode(github.model.catalogJson()).length;

  Future<void> sync({required int? Function(String) free}) async {
    final assets = SemanticSearchAssets(
      httpClient: github.client,
      freeBytesFor: free,
    );
    try {
      await assets.syncOne(mirror, tag);
    } finally {
      assets.dispose();
    }
  }

  Future<StorageFullException> refused({int free = 0}) async {
    try {
      await sync(free: (_) => free);
    } on StorageFullException catch (error) {
      return error;
    }
    fail('the sync was not refused');
  }

  test('a full drive is refused before any asset is written', () async {
    final error = await refused();

    expect(error.dir, mirror);
    expect(error.freeBytes, 0);
    expect(error.neededBytes, vectorsSize + manifestBytes() + modelBytes);
    final volume = p.rootPrefix(p.absolute(mirror));
    expect(
      error.message,
      AppL10n.strings.libraryDomain.mirrorNotEnoughDiskSpace(
        volume.isEmpty || volume == '/' ? mirror : volume,
        DiskSpaceProbe.formatBytes(error.neededBytes!),
        DiskSpaceProbe.formatBytes(0),
      ),
    );
    expect(github.downloads, [keyedManifestName(30)]);
    expect(Directory(mirror).existsSync(), isFalse);
  });

  test('the headroom is part of the question', () async {
    final needed = (await refused()).neededBytes!;

    expect((await refused(free: needed + headroom - 1)).freeBytes, isNotNull);

    await sync(free: (_) => needed + headroom);
    expect(github.downloads, contains(partName));
  });

  test('unknown free space does not block the download', () async {
    await sync(free: (_) => null);

    expect(github.downloads, contains(partName));
  });

  test('bytes already on the drive are not counted again', () async {
    final full = (await refused()).neededBytes!;
    final part = File(p.join(mirror, paths[partName]));
    await part.create(recursive: true);

    await part.writeAsBytes(List<int>.filled(200, 1));
    expect((await refused()).neededBytes, full - 200);

    await part.writeAsBytes(List<int>.filled(partSize, 1));
    expect((await refused()).neededBytes, full - partSize);
  });

  test(
    'a model reused from the earlier tool\'s set is counted once, as a copy',
    () async {
      await leaveSegmentsSet(
        p.join(temp.path, 'semantic'),
        29,
        model: github.model,
      );

      final error = await refused();

      expect(error.neededBytes, vectorsSize + manifestBytes() + modelBytes);
      expect(
        github.downloads.where(github.model.bytes.keys.contains),
        isEmpty,
        reason: 'the model is copied, not downloaded again',
      );
    },
  );

  group('a range download that was interrupted', () {
    const bounds = [0, 125, 250, 375, 500];

    /// Everything but the interrupted part, each with the room to join it.
    int othersNeed(int threshold) =>
        [
          for (final file in github.model.files) file.size,
          partSize,
          rotationSize,
          keysSize,
          addressesSize,
        ].fold<int>(
          0,
          (sum, size) => sum + size + (size >= threshold ? (size + 3) ~/ 4 : 0),
        );

    Future<void> leaveRanges({
      String? token,
      String? url,
      Object? etag,
      int lastRange = 125,
      int tail = 0,
    }) async {
      final dest = p.join(mirror, paths[partName]);
      final sha = hashOf(github.answers[urlOf(partName)]! as List<int>);
      await File(dest).create(recursive: true);
      await File(dest).writeAsBytes(List<int>.filled(125 + tail, 1));
      for (final (i, length) in [125, 125, lastRange].indexed) {
        await File('$dest.seg-${i + 1}').writeAsBytes(List.filled(length, 1));
      }
      await File('$dest.segments').writeAsString(
        jsonEncode({
          'v': 1,
          'token': token ?? sha,
          'url': url ?? urlOf(partName),
          'size': partSize,
          'sha256': sha,
          'etag': etag,
          'bounds': bounds,
          'assembled': 1,
        }),
      );
    }

    Future<StorageFullException> refusedWithRanges({
      int threshold = 100,
    }) async {
      final assets = _RangeAssets(github, threshold: threshold);
      addTearDown(assets.dispose);
      try {
        await assets.syncOne(mirror, tag);
      } on StorageFullException catch (error) {
        return error;
      }
      fail('the sync was not refused');
    }

    int neededWith(int threshold, int partNeeds) =>
        manifestBytes() + othersNeed(threshold) + partNeeds;

    test('is counted by the ranges already on the drive', () async {
      await leaveRanges(lastRange: 120);

      final error = await refusedWithRanges();

      expect(error.neededBytes, neededWith(100, 5 + 125));
    });

    test(
      'is not refused when the room covers the rest and the assembly',
      () async {
        await leaveRanges(lastRange: 120);
        final needed = neededWith(100, 5 + 125);
        final assets = _RangeAssets(github, free: needed + headroom);
        addTearDown(assets.dispose);

        try {
          await assets.syncOne(mirror, tag);
        } on StorageFullException {
          fail('the room covers what is needed');
        } on Object {
          // The fake host does not serve ranges; only the refusal matters here.
        }

        expect(github.downloads, contains(partName));
      },
    );

    test('ranges saved for another address are not counted', () async {
      await leaveRanges(url: 'https://example.test/other', lastRange: 120);

      final error = await refusedWithRanges();

      expect(error.neededBytes, neededWith(100, 375 + 125));
    });

    test(
      'a tail left by an interrupted assembly is not counted twice',
      () async {
        await leaveRanges(lastRange: 120, tail: 60);

        final error = await refusedWithRanges();

        expect(error.neededBytes, neededWith(100, 5 + 125));
      },
    );

    test(
      'ranges are not counted when the downloader would not split',
      () async {
        await leaveRanges(lastRange: 120);

        final error = await refusedWithRanges(threshold: 1000);

        expect(error.neededBytes, neededWith(1000, 375));
      },
    );

    test('a complete file with a leftover state needs nothing more', () async {
      await leaveRanges(lastRange: 120, tail: 375);

      final error = await refusedWithRanges();

      expect(error.neededBytes, neededWith(100, 0));
    });

    test(
      'ranges all downloaded but not yet assembled still need room to join',
      () async {
        await leaveRanges();

        final error = await refusedWithRanges();

        expect(error.neededBytes, neededWith(100, 125));
      },
    );

    test('another asset\'s ranges are not counted', () async {
      await leaveRanges(token: 'another-asset');

      final error = await refusedWithRanges();

      expect(error.neededBytes, neededWith(100, 375 + 125));
    });

    test('a malformed validator makes the range state unusable', () async {
      await leaveRanges(etag: 123);

      final error = await refusedWithRanges();

      expect(error.neededBytes, neededWith(100, 375 + 125));
    });
  });
}

class _RangeAssets extends SemanticSearchAssets {
  _RangeAssets(KeyedGithub github, {int free = 0, this.threshold = 100})
    : _github = github,
      super(httpClient: github.client, freeBytesFor: (_) => free);

  final KeyedGithub _github;
  final int threshold;

  @override
  PatchDownloader newDownloader({int? maxConnections}) => PatchDownloader(
    httpClient: _github.client,
    decompress: (_) async => null,
    maxConnections: 4,
    segmentThresholdBytes: threshold,
  );
}
