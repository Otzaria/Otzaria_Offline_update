import 'dart:io';

import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:test/test.dart';

import 'support/keyed_github.dart';
import 'support/semantic_fixtures.dart';

/// Stands in for the engine's downloader and replays what it reports to its
/// callbacks, so the byte counter and the stage text are tested without a
/// network or a real model.
class _ScriptedDownloader extends PatchDownloader {
  _ScriptedDownloader(this.script) : super(decompress: (_) async => null);

  final _Script script;

  @override
  Future<void> downloadToFile({
    required String url,
    required String destPath,
    int? expectedSize,
    String? expectedSha256,
    String? resumeToken,
    void Function(int downloaded, int? total)? onProgress,
    void Function(int verified, int total)? onVerifyProgress,
    void Function(int done, int total)? onAssembleProgress,
    void Function(int bytes)? onExistingBytes,
    bool Function()? isCancelled,
    int? connections,
  }) async {
    final size = expectedSize!;
    final file = File(destPath);
    await file.parent.create(recursive: true);
    final held = file.existsSync() ? file.lengthSync() : 0;
    script.requested.add(p.basename(destPath));
    var from = 0;
    if (held >= size) {
      onExistingBytes?.call(size);
      onProgress?.call(size, size);
      for (var done = size ~/ 4; done <= size; done += size ~/ 4) {
        onVerifyProgress?.call(done, size);
        if (done == size) break;
      }
      return;
    }
    if (held > 0) {
      onExistingBytes?.call(held);
      if (script.discardsPrefix) {
        onExistingBytes?.call(0);
      } else {
        from = held;
      }
    }
    if (script.assembles) {
      for (var done = size ~/ 2; done <= size; done += size ~/ 2) {
        onAssembleProgress?.call(done, size);
        if (done == size) break;
      }
    }
    for (var step = 1; step <= 4; step++) {
      final at = from + (size - from) * step ~/ 4;
      if (script.cancelAfterBytes case final limit? when at > limit) {
        await file.writeAsBytes(List<int>.filled(limit, 7));
        throw const PatchDownloadCancelled();
      }
      onProgress?.call(at, size);
    }
    await file.writeAsBytes(List<int>.filled(size, 7));
  }
}

class _Script {
  final requested = <String>[];
  bool discardsPrefix = false;
  bool assembles = false;
  int? cancelAfterBytes;
}

class _Assets extends SemanticSearchAssets {
  _Assets(this.script, {required super.httpClient})
    : super(
        scheduler: DownloadScheduler(maxConcurrent: 1),
        freeBytesFor: (_) => null,
      );

  final _Script script;

  @override
  PatchDownloader newDownloader({int? maxConnections}) =>
      _ScriptedDownloader(script);
}

void main() {
  late Directory temp;
  late String mirror;
  late KeyedGithub github;
  late Map<String, String> paths;
  late _Script script;
  late _Assets assets;

  const version = 30;
  final part = keyedPartName(version);
  final modelBytes = KeyedGithub().model.files.fold<int>(
    0,
    (sum, file) => sum + file.size,
  );
  // The other part, the rotation and the key files.
  final others = modelBytes + 500 + 64 + 300 + 30;
  final planned = others + 500;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('semantic-progress-test-');
    mirror = p.join(temp.path, 'mirror');
    github = keyedGithub(version);
    paths = await keyedPaths(github, version);
    script = _Script();
    assets = _Assets(script, httpClient: github.client);
  });

  tearDown(() async {
    assets.dispose();
    github.client.close();
    await temp.delete(recursive: true);
  });

  String vectorDest() => p.join(mirror, paths[part]);

  Future<void> leave(String path, int length) async {
    await Directory(p.dirname(path)).create(recursive: true);
    await File(path).writeAsBytes(List<int>.filled(length, 7));
  }

  ({List<(int, int?)> bytes, List<String> stages}) record = (
    bytes: [],
    stages: [],
  );

  Future<void> sync({
    void Function(int, int?)? onBytes,
    bool Function()? isCancelled,
  }) async {
    record = (bytes: <(int, int?)>[], stages: <String>[]);
    try {
      await assets.syncOne(
        mirror,
        libraryTagOf(version),
        onStage: record.stages.add,
        onBytesProgress: (done, total) {
          record.bytes.add((done, total));
          onBytes?.call(done, total);
        },
        isCancelled: isCancelled,
      );
    } finally {
      assets.dispose();
    }
  }

  void expectHonestCounter({required int net}) {
    final events = record.bytes;
    expect(events, isNotEmpty);
    var peak = 0;
    for (final (done, total) in events) {
      expect(done, greaterThanOrEqualTo(peak), reason: 'the counter went back');
      expect(done, lessThanOrEqualTo(total ?? done));
      peak = done;
    }
    expect(events.last, (net, net));
  }

  group('the byte counter', () {
    test('a clean start counts every byte once, never backwards', () async {
      await sync();

      expect(record.bytes.first, (0, planned));
      expectHonestCounter(net: planned);
      expect(record.bytes.map((e) => e.$2).toSet(), {planned});
    });

    test(
      'a partial file from before counts only what is still to come',
      () async {
        await leave(vectorDest(), 200);

        await sync();

        expectHonestCounter(net: planned - 200);
      },
    );

    test('a prefix the downloader throws away is counted again', () async {
      await leave(vectorDest(), 200);
      script.discardsPrefix = true;

      await sync();

      expectHonestCounter(net: planned);
    });

    test('a complete file counts nothing and leaves the total', () async {
      await leave(vectorDest(), 500);

      await sync();

      expectHonestCounter(net: others);
      expect(record.bytes.first.$2, others);
    });

    test('inside an outer aggregator the drive total only grows', () async {
      final shown = <(int, int?)>[];
      final outer = ByteProgressAggregator(
        onProgress: (done, total) => shown.add((done, total)),
      );
      final export = outer.slot();
      final semantic = outer.slot();
      // The library export finished: its slot reported what it had to bring.
      export.report(4000, 4000);
      await leave(vectorDest(), 200);

      await sync(onBytes: semantic.report);

      var peak = 0;
      for (final (done, _) in shown) {
        expect(done, greaterThanOrEqualTo(peak));
        peak = done;
      }
      expect(shown.last, (4000 + planned - 200, 4000 + planned - 200));
    });
  });

  group('verifying a file already on the drive', () {
    test('is a stage with a percent, never network bytes', () async {
      await leave(vectorDest(), 500);

      await sync();

      final verifying = record.stages.where(isLocalWorkStage).toList();
      expect(verifying, isNotEmpty);
      expect(
        verifying.first,
        AppL10n.strings.libraryDomain.exportVerifying(
          libraryTagOf(version),
          part,
          25,
        ),
      );
      expect(verifying.last, contains('100%'));
      expectHonestCounter(net: others);
    });

    test('hands the stage back to downloading when it ends', () async {
      await leave(vectorDest(), 500);

      await sync();

      expect(
        record.stages.last,
        AppL10n.strings.libraryDomain.semanticDownloading,
      );
    });

    test(
      'joining ranges is an assembling stage, never network bytes',
      () async {
        script.assembles = true;

        await sync();

        final local = record.stages.where(isLocalWorkStage).toList();
        expect(local.where((s) => s.contains(part)), hasLength(2));
        expect(
          local.first,
          AppL10n.strings.libraryDomain.exportAssembling(
            libraryTagOf(version),
            part,
            50,
          ),
        );
        expect(
          record.stages.last,
          AppL10n.strings.libraryDomain.semanticDownloading,
        );
        expectHonestCounter(net: planned);
      },
    );

    test('a download that verifies nothing shows no such stage', () async {
      await sync();

      expect(record.stages.where(isLocalWorkStage), isEmpty);
    });
  });

  group('cancelling and resuming', () {
    test('a cancel keeps the partial file and writes no manifest', () async {
      script.cancelAfterBytes = 300;
      Object? error;
      try {
        await sync();
      } on PatchDownloadCancelled catch (e) {
        error = e;
      }

      expect(error, isA<PatchDownloadCancelled>());
      expect(File(vectorDest()).lengthSync(), 300);
      expect(
        File(p.join(mirror, KeyedMirrorRecord.fileName)).existsSync(),
        isFalse,
      );
    });

    test('the next run resumes from the kept partial file', () async {
      script.cancelAfterBytes = 300;
      try {
        await sync();
      } on PatchDownloadCancelled {
        // The user closed the download; what arrived stays.
      }
      script.cancelAfterBytes = null;
      assets = _Assets(script, httpClient: github.client);

      await sync();

      expectHonestCounter(net: planned - 300);
      expect(File(vectorDest()).lengthSync(), 500);
      expect(
        File(p.join(mirror, KeyedMirrorRecord.fileName)).existsSync(),
        isTrue,
      );
    });
  });

  group('a model the earlier tool left on the drive', () {
    Future<void> plainSync() async {
      final online = SemanticSearchAssets(
        httpClient: github.client,
        freeBytesFor: (_) => null,
      );
      try {
        await online.syncOne(mirror, libraryTagOf(version));
      } finally {
        online.dispose();
      }
    }

    for (final (what, length) in [
      ('partial', 5),
      ('of another content', KeyedGithub().model.files.first.size),
    ]) {
      test('$what is never adopted', () async {
        final model = github.model.files.first;
        await leave(
          p.join(
            temp.path,
            'semantic',
            libraryTagOf(29),
            github.model.folder,
            model.name,
          ),
          length,
        );

        await plainSync();

        expect(github.downloads, contains(model.name));
        expect(
          File(p.join(mirror, paths[model.name])).readAsBytesSync(),
          github.model.bytes[model.name],
        );
      });
    }
  });
}
