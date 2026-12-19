import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:library_manager/src/services/library_parts_scratch.dart'
    show defaultPartsScratchRoot, partsScratchMaxIdle, partsScratchMinFreeBytes;
import 'package:path/path.dart' as p;

const _gib = 1024 * 1024 * 1024;

void main() {
  late Directory temp;
  late String mirror;
  late Directory root;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('parts-scratch-');
    mirror = p.join(temp.path, 'כונן נייד', 'OtzariaData', 'mirror', 'library');
    root = Directory(p.join(temp.path, 'מקומי עם רווחים', 'library-parts'));
  });

  tearDown(() => temp.deleteSync(recursive: true));

  String? choose({
    bool mirrorRemovable = true,
    bool scratchRemovable = false,
    int? free = 100 * _gib,
    int reserve = 0,
    Directory? scratchRoot,
  }) => choosePartsScratchDir(
    mirrorDir: mirror,
    isRemovable: (path) => p.isWithin(root.path, path) || path == root.path
        ? scratchRemovable
        : mirrorRemovable,
    freeBytesFor: (_) => free,
    root: scratchRoot ?? root,
    reserveBytes: reserve,
  );

  group('choosePartsScratchDir', () {
    test('a removable mirror gets a stable local directory', () {
      final first = choose();

      expect(first, root.path);
      expect(Directory(first!).existsSync(), isTrue);
      expect(choose(), first, reason: 'a rerun must find its parts');
    });

    test('a mirror on a fixed disk downloads straight to it', () {
      expect(choose(mirrorRemovable: false), isNull);
      expect(root.existsSync(), isFalse, reason: 'nothing is created');
    });

    test('a scratch that is itself on a removable drive is useless', () {
      expect(choose(scratchRemovable: true), isNull);
    });

    test('unknown free space is not a license', () {
      expect(choose(free: null), isNull);
    });

    test('free space below the floor falls back', () {
      expect(choose(free: partsScratchMinFreeBytes - 1), isNull);
      expect(choose(free: partsScratchMinFreeBytes), root.path);
    });

    test('the write-behind budget comes off the free space first', () {
      const free = 7 * _gib;
      expect(choose(free: free, reserve: 4 * _gib), root.path);
      expect(choose(free: free, reserve: 4 * _gib + 1), isNull);
    });

    test('a directory that cannot be created falls back', () {
      final blocker = File(p.join(temp.path, 'file'))..writeAsStringSync('x');

      expect(
        choose(scratchRoot: Directory(p.join(blocker.path, 'sub'))),
        isNull,
      );
    });

    test('a directory that cannot be written falls back', () {
      // The probe file's own name taken by a directory fails the write, also
      // as root, where permission bits would not.
      Directory(
        p.join(root.path, '.write-probe-$pid'),
      ).createSync(recursive: true);

      expect(choose(), isNull);
    });

    test('the default root is stable and under the temp directory', () {
      expect(
        defaultPartsScratchRoot().path,
        p.join(
          Directory.systemTemp.path,
          'OtzariaOfflineUpdate',
          'library-parts',
        ),
      );
    });
  });

  group('sweepStalePartsScratch', () {
    // A directory's own mtime cannot be set, so the clock moves instead.
    final now = DateTime.now().add(const Duration(days: 30));

    Directory part(String name, DateTime written) {
      final dir = Directory(p.join(root.path, name))
        ..createSync(recursive: true);
      final file = File(p.join(dir.path, 'seforim.db.zst.part-000'))
        ..writeAsBytesSync([1, 2, 3]);
      file.setLastModifiedSync(written);
      return dir;
    }

    test('removes only what nothing wrote to for a week', () {
      final old = part('old', now.subtract(partsScratchMaxIdle * 2));
      final fresh = part('fresh', now.subtract(const Duration(days: 1)));

      sweepStalePartsScratch(root: root, now: now);

      expect(old.existsSync(), isFalse);
      expect(fresh.existsSync(), isTrue);
    });

    test('a download that still writes into an old directory keeps it', () {
      final dir = part('active', now.subtract(partsScratchMaxIdle * 2));
      File(p.join(dir.path, 'seforim.db.zst.part-001'))
        ..writeAsBytesSync([1])
        ..setLastModifiedSync(now.subtract(const Duration(hours: 1)));

      sweepStalePartsScratch(root: root, now: now);

      expect(dir.existsSync(), isTrue);
    });

    test('a link inside the root is not followed out of it', () {
      final outside = Directory(p.join(temp.path, 'outside'))
        ..createSync(recursive: true);
      File(p.join(outside.path, 'keep')).writeAsBytesSync([1]);
      root.createSync(recursive: true);
      Link(p.join(root.path, 'link')).createSync(outside.path);

      sweepStalePartsScratch(root: root, now: now);

      expect(File(p.join(outside.path, 'keep')).existsSync(), isTrue);
    }, skip: Platform.isWindows);

    test('a missing root is fine', () {
      expect(
        () => sweepStalePartsScratch(root: root, now: now),
        returnsNormally,
      );
    });
  });
}
