import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/testing.dart';
import 'package:library_manager/src/services/semantic_catalog_store.dart';
import 'package:library_manager/src/services/semantic_search_assets.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_search_engine/otzaria_search_engine.dart'
    show SemanticVectorsInstallInput;
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

void main() {
  const version = 30;
  late Directory temp;
  late String mirror;
  late String machine;
  late String db;
  late String vectors;
  late Map<String, File> sources;
  late SemanticSearchAssets assets;
  late FakeVectorsEngine engine;
  var requests = 0;
  var openedEngines = 0;
  var removable = false;
  int? freeBytes;

  SemanticSearchAssets offline({
    bool readOnly = false,
    SemanticVectorsEngine? using,
    int? Function(String)? free,
  }) => SemanticSearchAssets(
    freeBytesFor:
        free ?? (path) => p.isWithin(machine, path) ? null : freeBytes,
    removableProbe: (_) => removable,
    mirrorReadOnly: readOnly,
    engineFactory: (_) async {
      openedEngines++;
      return using ?? engine;
    },
    httpClient: MockClient((request) async {
      requests++;
      fail('offline install sent a request to ${request.url}');
    }),
  );

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('semantic-source-validation-');
    mirror = p.join(temp.path, 'mirror');
    machine = p.join(temp.path, 'machine');
    db = p.join(machine, 'books', 'seforim.db');
    vectors = p.join(machine, 'vectors');
    final tag = libraryTagOf(version);
    final github = FakeVectorsGithub()..base(version);
    final online = SemanticSearchAssets(httpClient: github.client);
    try {
      await online.sync(mirrorDir: mirror, libraryTag: tag);
    } finally {
      online.dispose();
      github.client.close();
    }
    sources = {
      'model': File(p.join(mirror, tag, fixtureModel.folder, 'model.onnx')),
      'manifest': File(
        p.join(mirror, tag, 'vectors', baseManifestName(version)),
      ),
      'vectors': File(p.join(mirror, tag, 'vectors', baseSegmentName(version))),
    };
    await installModels(p.dirname(db));
    await File(db).writeAsString('live library');
    await writeInstalledSet(vectors, version: 29, windows: false);
    requests = 0;
    openedEngines = 0;
    removable = false;
    freeBytes = null;
    engine = FakeVectorsEngine(version: 29);
    assets = offline();
  });

  tearDown(() async {
    assets.dispose();
    await temp.delete(recursive: true);
  });

  Future<Map<String, List<int>>> snapshot() async => {
    await for (final file in Directory(machine).list(recursive: true))
      if (file is File)
        p.relative(file.path, from: machine): await file.readAsBytes(),
  };

  Future<void> install() =>
      assets.install(mirrorDir: mirror, dbPath: db, libraryVersion: version);

  Future<void> rejectsWithoutChanges(
    Matcher error, {
    Future<void> Function()? action,
  }) async {
    final before = await snapshot();
    await expectLater((action ?? install)(), throwsA(error));
    expect(await snapshot(), before);
    expect(openedEngines, 0);
    expect(engine.installs, isEmpty);
    expect(requests, 0);
  }

  Matcher localFailure(String message) => isA<FormatException>().having(
    (error) => error.message,
    'local failure',
    message,
  );

  test('a corrupt segment leaves a fresh installation untouched', () async {
    removable = true;
    freeBytes = 10 << 30;
    await Directory(vectors).delete(recursive: true);
    await Directory(
      p.join(p.dirname(db), fixtureModel.folder),
    ).delete(recursive: true);
    final source = sources['vectors']!;
    final bytes = await source.readAsBytes();
    bytes[0] ^= 1;
    await source.writeAsBytes(bytes);

    await rejectsWithoutChanges(isA<FormatException>());
    expect(await source.exists(), isFalse);
    expect(await Directory(vectors).exists(), isFalse);
  });

  test('a read-only mirror keeps a same-size damaged source', () async {
    assets.dispose();
    assets = offline(readOnly: true);
    final source = sources['vectors']!;
    final bytes = await source.readAsBytes();
    bytes[0] ^= 1;
    await source.writeAsBytes(bytes);

    await expectLater(install(), throwsA(isA<FormatException>()));

    expect(await source.exists(), isTrue);
  });

  for (final kind in ['model', 'manifest', 'vectors']) {
    test('a missing $kind source names the local file', () async {
      final source = sources[kind]!;
      await source.delete();
      await rejectsWithoutChanges(
        localFailure(
          AppL10n.strings.libraryDomain.localSourceNotFound(source.path),
        ),
      );
    });

    test('a truncated $kind source preserves the size mismatch', () async {
      final source = sources[kind]!;
      final bytes = await source.readAsBytes();
      await source.writeAsBytes(bytes.sublist(1));
      await rejectsWithoutChanges(
        localFailure(
          AppL10n.strings.libraryDomain.localFileSizeMismatch(
            bytes.length,
            bytes.length - 1,
            source.path,
          ),
        ),
      );
    });

    test('a same-size damaged $kind source preserves the hash failure and '
        'leaves the drive asking for a new download', () async {
      final source = sources[kind]!;
      final bytes = await source.readAsBytes();
      bytes[0] ^= 1;
      await source.writeAsBytes(bytes);
      await rejectsWithoutChanges(
        localFailure(
          AppL10n.strings.libraryDomain.localFileHashMismatch(source.path),
        ),
      );
      expect(await source.exists(), isFalse);
      expect(
        await assets.pending(
          mirrorDir: mirror,
          dbPath: db,
          libraryVersion: version,
        ),
        isFalse,
        reason: 'no longer offered from the drive once the file is gone',
      );
    });

    test('a damaged $kind source on a read-only drive still reports the '
        'hash failure', () async {
      if (kind == 'vectors') {
        removable = true;
        freeBytes = 10 << 30;
      }
      final source = sources[kind]!;
      final bytes = await source.readAsBytes();
      bytes[0] ^= 1;
      await source.writeAsBytes(bytes);
      await rejectsWithoutChanges(
        localFailure(
          AppL10n.strings.libraryDomain.localFileHashMismatch(source.path),
        ),
        action: () => IOOverrides.runZoned(
          install,
          createFile: (path) {
            final real = Zone.root.run(() => File(path));
            return path == source.path ? _UndeletableFile(real) : real;
          },
        ),
      );
      expect(await source.exists(), isTrue);
    });

    for (final operation in ['length', 'read']) {
      test('$kind source $operation failure preserves the I/O error', () async {
        final source = sources[kind]!;
        final failure = FileSystemException(
          'source read failed',
          source.path,
          const OSError('test I/O failure', 1234),
        );
        await rejectsWithoutChanges(
          same(failure),
          action: () => IOOverrides.runZoned(
            install,
            createFile: (path) {
              final real = Zone.root.run(() => File(path));
              return path == source.path
                  ? _UnreadableFile(real, failure, operation)
                  : real;
            },
          ),
        );
      });
    }
  }

  test('a damaged source drive keeps its storage classification', () async {
    final source = sources['vectors']!;
    removable = true;
    freeBytes = 10 << 30;
    final failure = FileSystemException(
      'source read failed',
      source.path,
      OSError('damaged media', Platform.isWindows ? 1392 : 5),
    );
    await rejectsWithoutChanges(
      isA<StorageCorruptException>()
          .having((error) => error.cause, 'original failure', same(failure))
          .having((error) => error.dir, 'drive folder', p.dirname(source.path)),
      action: () => IOOverrides.runZoned(
        install,
        createFile: (path) {
          final real = Zone.root.run(() => File(path));
          return path == source.path
              ? _UnreadableFile(real, failure, 'read')
              : real;
        },
      ),
    );
  });

  for (final kind in ['manifest', 'vectors', 'model']) {
    test(
      'assess names a damaged drive when the $kind file is unreadable',
      () async {
        final source = sources[kind]!;
        final failure = FileSystemException(
          'length failed',
          source.path,
          OSError('damaged media', Platform.isWindows ? 1392 : 5),
        );
        final status = await IOOverrides.runZoned(
          () =>
              assets.assess(mirrorDir: mirror, dbPath: db, libraryVersion: 30),
          createFile: (path) {
            final real = Zone.root.run(() => File(path));
            return path == source.path
                ? _UnreadableFile(real, failure, 'length')
                : real;
          },
        );
        expect(status.state, SmartSearchState.unverified);
        expect(status.error, isA<StorageCorruptException>());
        expect(status.message, contains(source.path));
      },
    );
  }

  test('a damaged copy on this computer leaves the drive file alone', () async {
    final source = sources['model']!;
    final target = p.join(p.dirname(db), fixtureModel.folder, 'model.onnx');
    await File(target).delete();
    await expectLater(
      IOOverrides.runZoned(
        install,
        createFile: (path) {
          final real = Zone.root.run(() => File(path));
          return path == '$target.tmp' ? _GarbledCopyFile(real) : real;
        },
      ),
      throwsA(
        localFailure(
          AppL10n.strings.libraryDomain.localFileHashMismatch('$target.tmp'),
        ),
      ),
    );
    expect(await source.exists(), isTrue);
    expect(engine.installs, isEmpty);
  });

  test('a drive manifest the tool cannot use is named as drive data', () async {
    final source = sources['manifest']!;
    final bytes = utf8.encode(jsonEncode({'kind': 'base'}));
    await source.writeAsBytes(bytes);
    await editMirrorMeta(mirror, (record) {
      (record['base'] as Map)
        ..['size'] = bytes.length
        ..['sha256'] = Sha256Stream.ofBytes(bytes);
    });
    await rejectsWithoutChanges(
      localFailure(AppL10n.strings.libraryDomain.semanticStatusDriveUnreadable),
    );
    expect(await source.exists(), isTrue);
  });

  test('an engine that applies another version is reported as drive data '
      'rather than a missing website file', () async {
    final installer = offline(using: _WrongVersionEngine(version: 29));
    addTearDown(installer.dispose);
    await expectLater(
      installer.install(mirrorDir: mirror, dbPath: db, libraryVersion: version),
      throwsA(
        localFailure(
          AppL10n.strings.libraryDomain.semanticStatusDriveUnreadable,
        ),
      ),
    );
    for (final source in sources.values) {
      expect(await source.exists(), isTrue);
    }
  });

  test('a missing mirror is reported as missing data on the drive', () async {
    await File(p.join(mirror, SemanticSearchAssets.manifestFileName)).delete();
    final cache = File(SemanticCatalogStore(mirror).path);
    final json = jsonDecode(await cache.readAsString()) as Map;
    json.remove('mirrorManifest');
    await cache.writeAsString(jsonEncode(json));
    await rejectsWithoutChanges(
      localFailure(
        AppL10n.strings.libraryDomain.semanticStatusNeedsDriveDownload,
      ),
    );
  });

  test(
    'a missing compatibility index keeps the committed mirror usable',
    () async {
      await File(
        p.join(mirror, SemanticSearchAssets.manifestFileName),
      ).delete();
      await install();
      expect(engine.installs, hasLength(1));
      expect(requests, 0);
    },
  );

  test('the local check does not hash the vector archive', () async {
    final source = sources['vectors']!;
    var reads = 0;
    final pending = await IOOverrides.runZoned(
      () => assets.pending(
        mirrorDir: mirror,
        dbPath: db,
        libraryVersion: version,
      ),
      createFile: (path) {
        final real = Zone.root.run(() => File(path));
        return path == source.path
            ? _UnreadableFile(
                real,
                FileSystemException('unexpected vector hash', path),
                'read',
                onRead: () => reads++,
              )
            : real;
      },
    );
    expect(pending, isTrue);
    expect(reads, 0);
    expect(requests, 0);
  });

  test(
    'a removable base is read once and the engine uses the verified copy',
    () async {
      removable = true;
      freeBytes = 10 << 30;
      final source = sources['vectors']!;
      final expected = await source.readAsBytes();
      var reads = 0;
      engine = FakeVectorsEngine(
        onInstall: (input) {
          expect(input.segmentPath, isNot(source.path));
          expect(p.basename(input.segmentPath), p.basename(source.path));
          expect(File(input.segmentPath).readAsBytesSync(), expected);
        },
      );
      await IOOverrides.runZoned(
        install,
        createFile: (path) {
          final real = Zone.root.run(() => File(path));
          return path == source.path
              ? _UnreadableFile(
                  real,
                  FileSystemException('unexpected vector error', path),
                  'none',
                  onRead: () => reads++,
                )
              : real;
        },
      );
      expect(reads, 1);
      expect(await File(engine.installs.single.segmentPath).exists(), isFalse);
    },
  );

  for (final reason in ['unknown space', 'low space', 'unavailable scratch']) {
    test('the removable base still installs directly with $reason', () async {
      removable = true;
      freeBytes = switch (reason) {
        'low space' => 16 << 20,
        'unavailable scratch' => 10 << 30,
        _ => null,
      };
      final source = sources['vectors']!;
      var refusedScratch = false;
      await IOOverrides.runZoned(
        install,
        createFile: (path) {
          if (reason == 'unavailable scratch' &&
              path != source.path &&
              p.basename(path) == p.basename(source.path)) {
            refusedScratch = true;
            throw FileSystemException('scratch write refused', path);
          }
          return Zone.root.run(() => File(path));
        },
      );
      expect(refusedScratch, reason == 'unavailable scratch');
      expect(engine.installs.single.segmentPath, source.path);
    });
  }

  test(
    'an unreadable installed model remains repairable from the drive',
    () async {
      final target = p.join(p.dirname(db), fixtureModel.folder, 'model.onnx');
      await IOOverrides.runZoned(
        install,
        createFile: (path) {
          final real = Zone.root.run(() => File(path));
          return path == target
              ? _UnreadableFile(
                  real,
                  FileSystemException('unreadable', path),
                  'read',
                )
              : real;
        },
      );
      expect(engine.installs, hasLength(1));
      expect(
        Sha256Stream.ofBytes(await File(target).readAsBytes()),
        Sha256Stream.ofBytes(fixtureModel.bytes['model.onnx']!),
      );
      expect(requests, 0);
    },
  );
}

class _WrongVersionEngine extends FakeVectorsEngine {
  _WrongVersionEngine({super.version});

  @override
  Future<({int libraryVersion, bool alreadyApplied})> install(
    SemanticVectorsInstallInput input, {
    bool Function()? isCancelled,
  }) async {
    final report = await super.install(input, isCancelled: isCancelled);
    return (libraryVersion: report.libraryVersion + 1, alreadyApplied: false);
  }
}

class _UndeletableFile implements File {
  _UndeletableFile(this._real);

  final File _real;

  @override
  String get path => _real.path;

  @override
  Future<bool> exists() => _real.exists();

  @override
  Future<int> length() => _real.length();

  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      _real.openRead(start, end);

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _real.readAsString(encoding: encoding);

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      _real.open(mode: mode);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => Future.error(
    FileSystemException('read-only drive', path, const OSError('denied', 5)),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName} is not forwarded');
}

/// Reads back one flipped byte, as a copy damaged on its way here would.
class _GarbledCopyFile implements File {
  _GarbledCopyFile(this._real);

  final File _real;

  @override
  String get path => _real.path;

  @override
  Future<bool> exists() => _real.exists();

  @override
  Future<int> length() => _real.length();

  @override
  Stream<List<int>> openRead([int? start, int? end]) async* {
    var first = true;
    await for (final chunk in _real.openRead(start, end)) {
      if (first && chunk.isNotEmpty) {
        first = false;
        yield [chunk.first ^ 1, ...chunk.skip(1)];
      } else {
        yield chunk;
      }
    }
  }

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      _real.open(mode: mode);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => _real.delete();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName} is not forwarded');
}

class _UnreadableFile implements File {
  _UnreadableFile(this._real, this._failure, this._operation, {this.onRead});

  final File _real;
  final FileSystemException _failure;
  final String _operation;
  final void Function()? onRead;

  @override
  String get path => _real.path;

  @override
  Future<bool> exists() =>
      _operation == 'exists' ? Future.error(_failure) : _real.exists();

  @override
  Future<int> length() =>
      _operation == 'length' ? Future.error(_failure) : _real.length();

  @override
  Stream<List<int>> openRead([int? start, int? end]) {
    onRead?.call();
    return _operation == 'none'
        ? _real.openRead(start, end)
        : Stream.error(_failure);
  }

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      _real.open(mode: mode);

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _operation == 'read'
      ? Future.error(_failure)
      : _real.readAsString(encoding: encoding);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName} is not forwarded');
}
