import 'dart:convert';
import 'dart:io';

import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

/// A multi-gigabyte vectors download must ask whether the drive has room
/// before the first write.
void main() {
  const headroom = DiskSpaceProbe.defaultHeadroomBytes;
  const segmentSize = 500;
  late Directory temp;
  late String mirror;
  late FakeVectorsGithub github;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('semantic-space-test-');
    mirror = p.join(temp.path, 'mirror');
    github = FakeVectorsGithub();
    await storeCatalog(mirror);
  });

  tearDown(() async {
    github.client.close();
    await temp.delete(recursive: true);
  });

  final modelBytes = fixtureModel.files.fold<int>(
    0,
    (sum, file) => sum + file.size,
  );

  int manifestBytes(int version) => utf8
      .encode(
        jsonEncode(
          github.manifestOf(
            to: version,
            file: baseSegmentName(version),
            segment: List<int>.generate(
              segmentSize,
              (i) => (i * 31 + version) % 251,
            ),
          ),
        ),
      )
      .length;

  Future<void> sync(int version, {required int? Function(String) free}) async {
    final assets = SemanticSearchAssets(
      httpClient: github.client,
      freeBytesFor: free,
    );
    try {
      await assets.sync(mirrorDir: mirror, libraryTag: libraryTagOf(version));
    } finally {
      assets.dispose();
    }
  }

  Future<StorageFullException> refused(int version, {int free = 0}) async {
    try {
      await sync(version, free: (_) => free);
    } on StorageFullException catch (error) {
      return error;
    }
    fail('the sync was not refused');
  }

  test('a full drive is refused before any asset is written', () async {
    github.base(30);

    final error = await refused(30);

    expect(error.dir, mirror);
    expect(error.freeBytes, 0);
    expect(error.neededBytes, segmentSize + manifestBytes(30) + modelBytes);
    final volume = p.rootPrefix(p.absolute(mirror));
    expect(
      error.message,
      AppL10n.strings.libraryDomain.mirrorNotEnoughDiskSpace(
        volume.isEmpty || volume == '/' ? mirror : volume,
        DiskSpaceProbe.formatBytes(error.neededBytes!),
        DiskSpaceProbe.formatBytes(0),
      ),
    );
    expect(github.downloads, [baseManifestName(30)]);
    expect(Directory(p.join(mirror, libraryTagOf(30))).existsSync(), isFalse);
  });

  test('the headroom is part of the question', () async {
    github.base(30);
    final needed = (await refused(30)).neededBytes!;

    expect(
      (await refused(30, free: needed + headroom - 1)).freeBytes,
      isNotNull,
    );

    await sync(30, free: (_) => needed + headroom);
    expect(github.downloads, contains(baseSegmentName(30)));
  });

  test('unknown free space does not block the download', () async {
    github.base(30);

    await sync(30, free: (_) => null);

    expect(github.downloads, contains(baseSegmentName(30)));
  });

  test('bytes already on the drive are not counted again', () async {
    github.base(30);
    final full = (await refused(30)).neededBytes!;
    final vectors = p.join(mirror, libraryTagOf(30), 'vectors');
    await Directory(vectors).create(recursive: true);
    final segment = File(p.join(vectors, baseSegmentName(30)));

    await segment.writeAsBytes(List<int>.filled(200, 1));
    expect((await refused(30)).neededBytes, full - 200);

    await segment.writeAsBytes(List<int>.filled(segmentSize, 1));
    expect((await refused(30)).neededBytes, full - segmentSize);
  });

  test(
    'a model reused from an older generation is counted once, as a copy',
    () async {
      github
        ..base(29)
        ..base(30);
      await sync(29, free: (_) => null);
      github.downloads.clear();

      final error = await refused(30);

      expect(error.neededBytes, segmentSize + manifestBytes(30) + modelBytes);
      expect(
        github.downloads.where(fixtureModel.bytes.keys.contains),
        isEmpty,
        reason: 'the model is copied, not downloaded again',
      );
    },
  );

  group('a range download that was interrupted', () {
    const bounds = [0, 125, 250, 375, 500];
    final segment = List<int>.generate(segmentSize, (i) => (i * 31 + 30) % 251);

    int modelNeeds(int threshold) => fixtureModel.files.fold<int>(
      0,
      (sum, file) =>
          sum + file.size + (file.size >= threshold ? (file.size + 3) ~/ 4 : 0),
    );

    Future<void> leaveRanges({
      String? token,
      String? url,
      Object? etag,
      int lastRange = 125,
      int tail = 0,
    }) async {
      final vectors = p.join(mirror, libraryTagOf(30), 'vectors');
      await Directory(vectors).create(recursive: true);
      final dest = p.join(vectors, baseSegmentName(30));
      await File(dest).writeAsBytes(List<int>.filled(125 + tail, 1));
      for (final (i, length) in [125, 125, lastRange].indexed) {
        await File('$dest.seg-${i + 1}').writeAsBytes(List.filled(length, 1));
      }
      await File('$dest.segments').writeAsString(
        jsonEncode({
          'v': 1,
          'token': token ?? Sha256Stream.ofBytes(segment),
          'url':
              url ??
              'https://github.com/Otzaria/SeforimLibrary/releases/download/'
                  '${fixtureModel.prefix}${libraryTagOf(30)}/'
                  '${baseSegmentName(30)}',
          'size': segmentSize,
          'sha256': Sha256Stream.ofBytes(segment),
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
        await assets.sync(mirrorDir: mirror, libraryTag: libraryTagOf(30));
      } on StorageFullException catch (error) {
        return error;
      }
      fail('the sync was not refused');
    }

    int neededWith(int threshold, int vectorsNeed) =>
        manifestBytes(30) + modelNeeds(threshold) + vectorsNeed;

    test('is counted by the ranges already on the drive', () async {
      github.base(30);
      await leaveRanges(lastRange: 120);

      final error = await refusedWithRanges();

      expect(error.neededBytes, neededWith(100, 5 + 125));
    });

    test(
      'is not refused when the room covers the rest and the assembly',
      () async {
        github.base(30);
        await leaveRanges(lastRange: 120);
        final needed = neededWith(100, 5 + 125);
        final assets = _RangeAssets(github, free: needed + headroom);
        addTearDown(assets.dispose);

        try {
          await assets.sync(mirrorDir: mirror, libraryTag: libraryTagOf(30));
        } on StorageFullException {
          fail('the room covers what is needed');
        } on Object {
          // The fake host does not serve ranges; only the refusal matters here.
        }

        expect(github.downloads, contains(baseSegmentName(30)));
      },
    );

    test('ranges saved for another address are not counted', () async {
      github.base(30);
      await leaveRanges(url: 'https://example.test/other', lastRange: 120);

      final error = await refusedWithRanges();

      expect(error.neededBytes, neededWith(100, 375 + 125));
    });

    test(
      'a tail left by an interrupted assembly is not counted twice',
      () async {
        github.base(30);
        await leaveRanges(lastRange: 120, tail: 60);

        final error = await refusedWithRanges();

        expect(error.neededBytes, neededWith(100, 5 + 125));
      },
    );

    test(
      'ranges are not counted when the downloader would not split',
      () async {
        github.base(30);
        await leaveRanges(lastRange: 120);

        final error = await refusedWithRanges(threshold: 1000);

        expect(error.neededBytes, neededWith(1000, 375));
      },
    );

    test('a complete file with a leftover state needs nothing more', () async {
      github.base(30);
      await leaveRanges(lastRange: 120, tail: 375);

      final error = await refusedWithRanges();

      expect(error.neededBytes, neededWith(100, 0));
    });

    test(
      'ranges all downloaded but not yet assembled still need room to join',
      () async {
        github.base(30);
        await leaveRanges();

        final error = await refusedWithRanges();

        expect(error.neededBytes, neededWith(100, 125));
      },
    );

    test('another asset\'s ranges are not counted', () async {
      github.base(30);
      await leaveRanges(token: 'another-asset');

      final error = await refusedWithRanges();

      expect(error.neededBytes, neededWith(100, 375 + 125));
    });

    test('a malformed validator makes the range state unusable', () async {
      github.base(30);
      await leaveRanges(etag: 123);

      final error = await refusedWithRanges();

      expect(error.neededBytes, neededWith(100, 375 + 125));
    });
  });
}

class _RangeAssets extends SemanticSearchAssets {
  _RangeAssets(FakeVectorsGithub github, {int free = 0, this.threshold = 100})
    : _github = github,
      super(httpClient: github.client, freeBytesFor: (_) => free);

  final FakeVectorsGithub _github;
  final int threshold;

  @override
  PatchDownloader newDownloader({int? maxConnections}) => PatchDownloader(
    httpClient: _github.client,
    decompress: (_) async => null,
    maxConnections: 4,
    segmentThresholdBytes: threshold,
  );
}
