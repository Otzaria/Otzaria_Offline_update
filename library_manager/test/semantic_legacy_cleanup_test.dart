import 'dart:convert';
import 'dart:io';

import 'package:library_manager/src/services/library_state_store.dart';
import 'package:library_manager/src/services/semantic_legacy_cleanup.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _round2 =
    'ArieLLL123/judaic-semantic-round2-onnx-zayit@1ec8dc68888bcea774ae9f735b2fe7cd9dc7f3ca';

void main() {
  late Directory root;
  late String mirror;
  late String state;

  setUp(() {
    root = Directory.systemTemp.createTempSync('semantic_legacy_cleanup_');
    mirror = p.join(root.path, 'mirror');
    state = p.join(root.path, 'state');
    Directory(mirror).createSync();
    Directory(state).createSync();
  });

  tearDown(() {
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // A handle left open by a test; the OS temp cleanup gets it.
    }
  });

  File write(String path, String text) => File(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  String manifest(String family, List<String> files) => jsonEncode({
    'kind': 'base',
    'identity': {
      'model': {'family_id': family},
    },
    'files': [
      for (final f in files) {'file': f, 'size': 1, 'sha256': 'x'},
    ],
  });

  String oldSemanticJson() => jsonEncode({
    'libraryTag': 'v1-a',
    'libraryVersion': 1,
    'plans': [
      {'generation': 'round2', 'libraryTag': 'v1-a', 'libraryVersion': 1},
      {'generation': 'qa491', 'libraryTag': 'v1-a', 'libraryVersion': 1},
    ],
  });

  Map<String, dynamic> readState() =>
      jsonDecode(File(p.join(state, 'library_state.json')).readAsStringSync())
          as Map<String, dynamic>;

  String hint(List<String> tags) => jsonEncode({
    'engine': {'lineTextVersion': 4, 'keyVersion': 1},
    'releases': {
      for (final tag in tags)
        tag: {'key': 'k', 'lineTextVersion': 3, 'keyVersion': 1},
    },
  });

  void age(String path) => File(
    path,
  ).setLastModifiedSync(DateTime.now().subtract(const Duration(days: 2)));

  void seedMirror() {
    write(p.join(mirror, 'semantic.json'), oldSemanticJson());
    write(
      p.join(mirror, 'semantic-incompatible.json'),
      hint(['vectors-v1-a', 'vectors-qa491-windows-v1-a']),
    );
    write(p.join(mirror, 'semantic-model-catalog.json'), '{"keep":1}');
    write(p.join(mirror, 'library.db'), 'db');
    write(p.join(mirror, 'notes.txt'), 'unknown');
    final gen = p.join(mirror, 'v1-a');
    write(p.join(gen, 'meivin-round2-onnx', 'model.json'), 'm');
    write(p.join(gen, 'meivin-round2-onnx', 'a.onnx.resume'), 'r');
    write(p.join(gen, 'meivin-qa491-onnx', 'query.int8.onnx'), 'q');
    write(p.join(gen, 'semantic-catalog-new', 'model.json'), 'current');
    write(
      p.join(gen, 'vectors', 'old-base.json'),
      manifest(_round2, ['old.oxv.zst', 'shared.bin']),
    );
    write(p.join(gen, 'vectors', 'old.oxv.zst'), 'o');
    write(p.join(gen, 'vectors', 'old.oxv.zst.segments'), 's');
    write(p.join(gen, 'vectors', 'old.oxv.zst.lock'), 'l');
    write(p.join(gen, 'vectors', 'shared.bin'), 'shared');
    write(
      p.join(gen, 'vectors', 'new-base.json'),
      manifest('example/new-family', ['new.oxv.zst', 'shared.bin']),
    );
    write(p.join(gen, 'vectors', 'new.oxv.zst'), 'n');
    write(p.join(gen, 'vectors', 'stray.dat'), 'unknown');
    age(p.join(gen, 'meivin-round2-onnx', 'a.onnx.resume'));
    age(p.join(gen, 'vectors', 'old.oxv.zst.segments'));
  }

  void seedState() {
    write(
      p.join(state, 'library_state.json'),
      jsonEncode({
        'other': 7,
        'semanticMachines': {
          'old1': {'generation': 'round2', 'family': 'legacy'},
          'old2': {'generation': 'unknown', 'setGeneration': 'qa491'},
          'unknown': {'generation': 'unknown', 'family': 'none'},
          'newer': {'profile': 'catalog-x'},
        },
      }),
    );
  }

  test('removes old leftovers and keeps everything else', () async {
    seedMirror();
    seedState();
    final result = await cleanSemanticLegacyLeftovers(
      mirrorDir: mirror,
      stateStore: LibraryStateStore.inDir(state),
      readOnly: false,
    );
    expect(result.failed, 0);
    expect(File(p.join(mirror, 'semantic.json')).existsSync(), isFalse);
    expect(
      File(p.join(mirror, 'semantic-incompatible.json')).existsSync(),
      isFalse,
    );
    final gen = p.join(mirror, 'v1-a');
    expect(Directory(p.join(gen, 'meivin-round2-onnx')).existsSync(), isFalse);
    expect(Directory(p.join(gen, 'meivin-qa491-onnx')).existsSync(), isFalse);
    for (final gone in [
      'old-base.json',
      'old.oxv.zst',
      'old.oxv.zst.segments',
    ]) {
      expect(
        File(p.join(gen, 'vectors', gone)).existsSync(),
        isFalse,
        reason: gone,
      );
    }
    for (final kept in [
      p.join(mirror, 'semantic-model-catalog.json'),
      p.join(mirror, 'library.db'),
      p.join(mirror, 'notes.txt'),
      p.join(gen, 'semantic-catalog-new', 'model.json'),
      p.join(gen, 'vectors', 'old.oxv.zst.lock'),
      p.join(gen, 'vectors', 'shared.bin'),
      p.join(gen, 'vectors', 'new-base.json'),
      p.join(gen, 'vectors', 'new.oxv.zst'),
      p.join(gen, 'vectors', 'stray.dat'),
    ]) {
      expect(File(kept).existsSync(), isTrue, reason: kept);
    }
    final machines = readState()['semanticMachines'] as Map;
    expect(machines.keys, unorderedEquals(['unknown', 'newer']));
    expect(readState()['other'], 7);
  });

  test('is idempotent', () async {
    seedMirror();
    seedState();
    await cleanSemanticLegacyLeftovers(
      mirrorDir: mirror,
      stateStore: LibraryStateStore.inDir(state),
      readOnly: false,
    );
    final second = await cleanSemanticLegacyLeftovers(
      mirrorDir: mirror,
      stateStore: LibraryStateStore.inDir(state),
      readOnly: false,
    );
    expect(second.deleted, 0);
    expect(second.failed, 0);
  });

  test(
    'old model cleanup preserves lock inodes and their parent directories',
    () async {
      seedMirror();
      final model = p.join(mirror, 'v1-a', 'meivin-round2-onnx');
      final lock = write(
        p.join(model, 'nested', 'model.onnx.LOCK'),
        'lock inode',
      );
      write(p.join(model, 'nested', 'obsolete.bin'), 'old');
      await cleanSemanticLegacyLeftovers(mirrorDir: mirror, readOnly: false);
      expect(lock.readAsStringSync(), 'lock inode');
      expect(File(p.join(model, 'model.json')).existsSync(), isFalse);
      expect(
        File(p.join(model, 'nested', 'obsolete.bin')).existsSync(),
        isFalse,
      );
    },
  );

  test('read-only touches nothing', () async {
    seedMirror();
    seedState();
    final before = [for (final e in root.listSync(recursive: true)) e.path]
      ..sort();
    final stateBefore = File(
      p.join(state, 'library_state.json'),
    ).readAsStringSync();
    final result = await cleanSemanticLegacyLeftovers(
      mirrorDir: mirror,
      stateStore: LibraryStateStore.inDir(state),
      readOnly: true,
    );
    expect(result.deleted, 0);
    expect(
      [for (final e in root.listSync(recursive: true)) e.path]..sort(),
      before,
    );
    expect(
      File(p.join(state, 'library_state.json')).readAsStringSync(),
      stateBefore,
    );
  });

  test('a semantic.json that is not old-format stays', () async {
    write(
      p.join(mirror, 'semantic.json'),
      jsonEncode({
        'libraryTag': 'v1-a',
        'libraryVersion': 1,
        'plans': [
          {'generation': 'round2'},
          {'profile': 'catalog-x'},
        ],
      }),
    );
    write(p.join(mirror, 'semantic.json.bak'), 'not json');
    await cleanSemanticLegacyLeftovers(mirrorDir: mirror, readOnly: false);
    expect(File(p.join(mirror, 'semantic.json')).existsSync(), isTrue);
    expect(File(p.join(mirror, 'semantic.json.bak')).existsSync(), isTrue);
  });

  test('missing or invalid targets do not throw', () async {
    write(p.join(state, 'library_state.json'), '{not json');
    final result = await cleanSemanticLegacyLeftovers(
      mirrorDir: p.join(root.path, 'absent'),
      stateStore: LibraryStateStore.inDir(state),
      readOnly: false,
    );
    expect(result.deleted, 0);
    final asFile = write(p.join(root.path, 'plain-file'), 'x');
    await cleanSemanticLegacyLeftovers(
      mirrorDir: asFile.path,
      stateStore: LibraryStateStore.inDir(asFile.path),
      readOnly: false,
    );
    expect(
      File(p.join(state, 'library_state.json.corrupt')).readAsStringSync(),
      '{not json',
      reason: 'the store sets an unreadable file aside, as for any write',
    );
  });

  test('a locked file is logged and skipped, the rest is cleaned', () async {
    seedMirror();
    final locked = File(p.join(mirror, 'semantic-incompatible.json'));
    final handle = locked.openSync(mode: FileMode.append);
    final logs = <String>[];
    try {
      final result = await cleanSemanticLegacyLeftovers(
        mirrorDir: mirror,
        readOnly: false,
        log: logs.add,
      );
      expect(
        Directory(p.join(mirror, 'v1-a', 'meivin-round2-onnx')).existsSync(),
        isFalse,
      );
      if (Platform.isWindows) {
        expect(result.failed, greaterThan(0));
        expect(locked.existsSync(), isTrue);
        expect(logs.any((l) => l.contains('could not delete')), isTrue);
      }
    } finally {
      handle.closeSync();
    }
  });

  group('semantic-incompatible.json', () {
    Future<void> run() =>
        cleanSemanticLegacyLeftovers(mirrorDir: mirror, readOnly: false);

    test('a hint of the current design survives', () async {
      final current = hint(['vectors-daas-p256-windows-v1-a']);
      final file = write(p.join(mirror, 'semantic-incompatible.json'), current);
      await run();
      expect(file.readAsStringSync(), current);
    });

    test('a hint that also names a current release survives', () async {
      final mixed = hint(['vectors-v1-a', 'vectors-daas-p256-windows-v1-a']);
      final file = write(p.join(mirror, 'semantic-incompatible.json'), mixed);
      await run();
      expect(file.existsSync(), isTrue);
    });

    test('an empty or unreadable hint survives', () async {
      final file = write(p.join(mirror, 'semantic-incompatible.json'), '{}');
      await run();
      expect(file.existsSync(), isTrue);
      file.writeAsStringSync('{broken');
      await run();
      expect(file.existsSync(), isTrue);
    });

    test('a hint naming only old-design releases goes', () async {
      final file = write(
        p.join(mirror, 'semantic-incompatible.json'),
        hint(['vectors-v1-a']),
      );
      await run();
      expect(file.existsSync(), isFalse);
    });
  });

  group('while a download may run', () {
    test('a recent download file keeps its old model folder', () async {
      seedMirror();
      final resume = p.join(
        mirror,
        'v1-a',
        'meivin-round2-onnx',
        'a.onnx.resume',
      );
      File(resume).setLastModifiedSync(DateTime.now());
      await cleanSemanticLegacyLeftovers(mirrorDir: mirror, readOnly: false);
      expect(File(resume).existsSync(), isTrue);
      expect(
        Directory(p.join(mirror, 'v1-a', 'meivin-qa491-onnx')).existsSync(),
        isFalse,
        reason: 'a folder without such files still goes',
      );
    });

    test('a recent download file keeps the vectors folder untouched', () async {
      seedMirror();
      final segments = p.join(
        mirror,
        'v1-a',
        'vectors',
        'old.oxv.zst.segments',
      );
      File(segments).setLastModifiedSync(DateTime.now());
      await cleanSemanticLegacyLeftovers(mirrorDir: mirror, readOnly: false);
      for (final kept in ['old-base.json', 'old.oxv.zst']) {
        expect(
          File(p.join(mirror, 'v1-a', 'vectors', kept)).existsSync(),
          isTrue,
          reason: kept,
        );
      }
    });

    test('busy from the start deletes nothing', () async {
      seedMirror();
      seedState();
      final before = [for (final e in root.listSync(recursive: true)) e.path]
        ..sort();
      final result = await cleanSemanticLegacyLeftovers(
        mirrorDir: mirror,
        stateStore: LibraryStateStore.inDir(state),
        readOnly: false,
        busy: () => true,
      );
      expect(result.deleted, 0);
      expect(
        [for (final e in root.listSync(recursive: true)) e.path]..sort(),
        before,
      );
      expect((readState()['semanticMachines'] as Map).length, 4);
    });

    test('a download starting mid-way stops the remaining steps', () async {
      seedMirror();
      seedState();
      var started = false;
      final result = await cleanSemanticLegacyLeftovers(
        mirrorDir: mirror,
        stateStore: LibraryStateStore.inDir(state),
        readOnly: false,
        busy: () => started,
        log: (message) {
          if (message.contains('deleted')) started = true;
        },
      );
      expect(result.deleted, 1);
      expect(
        (readState()['semanticMachines'] as Map).length,
        4,
        reason: 'the state file is left for a later pass',
      );
    });
  });

  test('a link inside an old folder keeps the folder and its target', () async {
    seedMirror();
    final outside = write(p.join(root.path, 'outside', 'precious.txt'), 'x');
    final folder = p.join(mirror, 'v1-a', 'meivin-round2-onnx');
    try {
      Link(p.join(folder, 'link')).createSync(outside.parent.path);
    } on FileSystemException {
      markTestSkipped('symbolic links are not available here');
      return;
    }
    await cleanSemanticLegacyLeftovers(mirrorDir: mirror, readOnly: false);
    expect(outside.existsSync(), isTrue);
    expect(Directory(folder).existsSync(), isTrue);
  });

  test('a throwing logger does not break the cleanup', () async {
    seedMirror();
    await cleanSemanticLegacyLeftovers(
      mirrorDir: mirror,
      readOnly: false,
      log: (_) => throw StateError('log'),
    );
    expect(File(p.join(mirror, 'semantic.json')).existsSync(), isFalse);
  });
}
