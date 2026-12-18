import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

/// One vectors file over loopback, with Range + If-Range on a fixed ETag. A
/// chunk delay keeps the body in flight while other assets work.
class _Server {
  _Server(this.body, {this.chunkDelay = Duration.zero, this.interruptAt});

  final Uint8List body;
  final Duration chunkDelay;
  final int? interruptAt;
  final ranges = <String?>[];
  late final HttpServer _server;

  int get port => _server.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((request) async {
      final range = request.headers.value('range');
      ranges.add(range);
      final partial =
          range != null && request.headers.value('if-range') == '"v1"';
      final from = partial
          ? int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!)
          : 0;
      final chunk = body.sublist(from);
      final response = request.response
        ..statusCode = partial ? 206 : 200
        ..contentLength = chunk.length;
      response.headers.set('etag', '"v1"');
      if (partial) {
        response.headers.set(
          'content-range',
          'bytes $from-${body.length - 1}/${body.length}',
        );
      }
      if (ranges.length == 1 && interruptAt != null) {
        // Keep the advertised length and ETag so the retry resumes from disk.
        final socket = await response.detachSocket();
        socket.add(chunk.sublist(0, interruptAt));
        await socket.close();
        return;
      }
      for (var at = 0; at < chunk.length; at += 50) {
        response.add(chunk.sublist(at, (at + 50).clamp(0, chunk.length)));
        await response.flush();
        if (chunkDelay > Duration.zero) await Future<void>.delayed(chunkDelay);
      }
      await response.close();
    });
  }

  Future<void> stop() => _server.close(force: true);
}

class _Routed extends http.BaseClient {
  _Routed(this.rest, this.port, this.routedName);

  final http.Client rest;
  final int port;
  final String routedName;
  final inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.url.pathSegments.last != routedName) return rest.send(request);
    return inner.send(
      http.Request(
        request.method,
        Uri.parse('http://127.0.0.1:$port/$routedName'),
      )..headers.addAll(request.headers),
    );
  }
}

class _Assets extends SemanticSearchAssets {
  _Assets(
    this.routed, {
    required super.httpClient,
    required this.onAssetProgress,
    int concurrent = 1,
  }) : super(
         scheduler: DownloadScheduler(maxConcurrent: concurrent),
         freeBytesFor: (_) => null,
       );

  final http.Client routed;
  final void Function(String url) onAssetProgress;

  @override
  PatchDownloader newDownloader({int? maxConnections}) =>
      _ObservedDownloader(httpClient: routed, onAssetProgress: onAssetProgress);
}

class _ObservedDownloader extends PatchDownloader {
  _ObservedDownloader({
    required super.httpClient,
    required this.onAssetProgress,
  }) : super(
         decompress: (_) async => null,
         maxConnections: 1,
         networkRetryDelays: const [Duration.zero],
       );

  final void Function(String url) onAssetProgress;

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
    int? connections,
    bool Function()? isCancelled,
  }) => super.downloadToFile(
    url: url,
    destPath: destPath,
    expectedSize: expectedSize,
    expectedSha256: expectedSha256,
    resumeToken: resumeToken,
    onProgress: (done, total) {
      onProgress?.call(done, total);
      onAssetProgress(url);
    },
    onVerifyProgress: onVerifyProgress,
    onAssembleProgress: onAssembleProgress,
    onExistingBytes: onExistingBytes,
    connections: connections,
    isCancelled: isCancelled,
  );
}

void main() {
  const version = 30;
  final segmentName = baseSegmentName(version);
  final tag = libraryTagOf(version);
  final downloading = AppL10n.strings.libraryDomain.semanticDownloading;

  late Directory temp;
  late String mirror;
  late FakeVectorsGithub github;
  late Uint8List segment;
  late _Server server;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('semantic-stage-');
    mirror = p.join(temp.path, 'mirror');
    github = FakeVectorsGithub()..base(version);
    segment = Uint8List.fromList(
      await github.client.readBytes(
        Uri.parse(
          'https://github.com/Otzaria/SeforimLibrary/releases/download/'
          '${fixtureModel.prefix}$tag/$segmentName',
        ),
      ),
    );
  });

  tearDown(() async {
    await server.stop();
    github.client.close();
    await temp.delete(recursive: true);
  });

  String vectorDest() => p.join(mirror, tag, 'vectors', segmentName);

  Future<void> leave(String dest, List<int> bytes, String token) async {
    await Directory(p.dirname(dest)).create(recursive: true);
    await File(dest).writeAsBytes(bytes);
    await File(
      PatchDownloader.resumeSidecarPath(dest),
    ).writeAsString('$token\n"v1"');
  }

  Future<void> models() =>
      installModels(p.join(mirror, tag, fixtureModel.folder));

  /// Every stage seen, and the one showing at each arrival of new bytes.
  Future<
    ({List<String> stages, List<String> atBytes, List<String> atVectorBytes})
  >
  sync({int concurrent = 1}) async {
    final stages = <String>[];
    final atBytes = <String>[];
    final atVectorBytes = <String>[];
    var stage = '';
    var last = 0;
    final assets = _Assets(
      _Routed(github.client, server.port, segmentName),
      httpClient: github.client,
      concurrent: concurrent,
      onAssetProgress: (url) {
        if (Uri.parse(url).pathSegments.last == segmentName) {
          atVectorBytes.add(stage);
        }
      },
    );
    try {
      await assets.sync(
        mirrorDir: mirror,
        libraryTag: tag,
        onStage: (value) {
          stage = value;
          stages.add(value);
        },
        onBytesProgress: (done, _) {
          if (done > last) atBytes.add(stage);
          last = done;
        },
      );
    } finally {
      assets.dispose();
    }
    return (stages: stages, atBytes: atBytes, atVectorBytes: atVectorBytes);
  }

  test(
    'prefix verified, then the rest arrives: stage is downloading',
    () async {
      server = _Server(segment);
      await server.start();
      await leave(
        vectorDest(),
        segment.sublist(0, 10),
        Sha256Stream.ofBytes(segment),
      );
      await models();

      final run = await sync();

      expect(server.ranges, ['bytes=10-']);
      expect(run.stages.where(isLocalWorkStage), isNotEmpty);
      expect(run.atBytes, isNotEmpty);
      expect(run.atBytes, everyElement(downloading));
      expect(run.stages.last, downloading);
      expect(File(vectorDest()).readAsBytesSync(), segment);
    },
  );

  test('a retry finishes with a visible full-file verification', () async {
    server = _Server(segment, interruptAt: 50);
    await server.start();
    await models();

    final run = await sync();

    expect(server.ranges, [null, 'bytes=50-']);
    expect(run.atVectorBytes, isNotEmpty);
    expect(run.atVectorBytes, everyElement(downloading));
    expect(
      run.stages,
      contains(
        AppL10n.strings.libraryDomain.exportVerifying(tag, segmentName, 100),
      ),
    );
    expect(run.stages.last, downloading);
    expect(File(vectorDest()).readAsBytesSync(), segment);
  });

  test('a corrupt prefix triggers one clean download', () async {
    server = _Server(segment);
    await server.start();
    final corrupt = Uint8List.fromList(segment.sublist(0, 10))..[3] ^= 0xff;
    await leave(vectorDest(), corrupt, Sha256Stream.ofBytes(segment));
    await models();

    final run = await sync();

    expect(server.ranges, ['bytes=10-', null]);
    expect(run.atBytes, everyElement(downloading));
    expect(File(vectorDest()).readAsBytesSync(), segment);
  });

  test('a corrupt whole file: verified, dropped, then downloaded', () async {
    server = _Server(segment);
    await server.start();
    final corrupt = Uint8List.fromList(segment)..[3] ^= 0xff;
    await leave(vectorDest(), corrupt, Sha256Stream.ofBytes(segment));
    await models();

    final run = await sync();

    expect(
      run.stages.where(isLocalWorkStage).any((s) => s.contains('100%')),
      isTrue,
    );
    expect(server.ranges, [null]);
    expect(run.atBytes, isNotEmpty);
    expect(run.atBytes, everyElement(downloading));
    expect(run.stages.last, downloading);
    expect(File(vectorDest()).readAsBytesSync(), segment);
  });

  test('an intact whole file: verified only, stage cleared', () async {
    server = _Server(segment);
    await server.start();
    await leave(vectorDest(), segment, Sha256Stream.ofBytes(segment));
    await models();

    final run = await sync();

    expect(server.ranges, isEmpty);
    expect(run.stages.where(isLocalWorkStage), isNotEmpty);
    expect(run.stages.last, downloading);
  });

  test('one asset verifies while another downloads: no stage sticks', () async {
    server = _Server(segment, chunkDelay: const Duration(milliseconds: 40));
    await server.start();
    await leave(
      vectorDest(),
      segment.sublist(0, 10),
      Sha256Stream.ofBytes(segment),
    );
    // A complete but corrupt model file: the engine verifies it, drops it and
    // downloads it again while the vectors are still streaming.
    final model = fixtureModel.files.first;
    final modelDest = p.join(mirror, tag, fixtureModel.folder, model.name);
    await leave(modelDest, Uint8List(model.size), model.sha256);

    final run = await sync(concurrent: 3);

    final local = run.stages.where(isLocalWorkStage).toList();
    expect(local.any((s) => s.contains(model.name)), isTrue, reason: '$local');
    // Observe this asset's progress, not the aggregate: a model can download
    // while the vectors are still verifying their prefix. Async file I/O makes
    // that valid overlap visible, so aggregate bytes cannot identify the asset.
    expect(run.atVectorBytes, isNotEmpty);
    expect(
      run.atVectorBytes.where((s) => s.contains(segmentName)),
      isEmpty,
      reason: '${run.atVectorBytes}',
    );
    expect(run.stages.last, downloading);
    expect(File(vectorDest()).readAsBytesSync(), segment);
  });
}
