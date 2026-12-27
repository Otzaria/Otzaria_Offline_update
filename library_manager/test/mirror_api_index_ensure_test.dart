import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:library_manager/library_manager.dart';
import 'package:path/path.dart' as p;

/// `ensureMirrorApiIndexCurrent`: what a hand-off to Otzaria checks first.
void main() {
  const tag = 'v40-20261201064231';
  late Directory root;
  late String mirror;

  void writeLibrary(List<String> assets) {
    for (final name in assets) {
      File(p.join(mirror, 'library', 'assets', tag, name))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync([1]);
    }
    Directory(p.join(mirror, 'library')).createSync(recursive: true);
    File(p.join(mirror, 'library', 'releases.json')).writeAsStringSync(
      jsonEncode({
        'formatVersion': 1,
        'releases': [
          {
            'tag': tag,
            'isPrerelease': false,
            'isDraft': false,
            'publishedAt': '2026-12-01T06:42:31.000Z',
            'assets': [
              for (final name in assets)
                {'name': name, 'downloadUrl': 'assets/$tag/$name', 'size': 1},
            ],
          },
        ],
      }),
    );
  }

  LibraryManager manager({bool readOnly = false}) {
    final m = LibraryManager(dataDir: root.path, mirrorReadOnly: readOnly);
    addTearDown(m.dispose);
    return m;
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('mirror-api-ensure-');
    mirror = p.join(root.path, 'mirror');
    Directory(mirror).createSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('a stale index is rewritten, a current one is left', () async {
    writeLibrary(['a.bin']);
    final m = manager();
    expect(await m.ensureMirrorApiIndexCurrent(), isTrue);

    writeLibrary(['a.bin', 'b.bin']);
    expect(await MirrorApiIndexWriter.isCurrent(mirror), isFalse);
    expect(await m.ensureMirrorApiIndexCurrent(), isTrue);
    expect(
      File(
        p.join(mirror, MirrorApiIndexWriter.indexFileName),
      ).readAsStringSync(),
      contains('b.bin'),
    );
  });

  test('a read-only drive with a stale index stays not current', () async {
    writeLibrary(['a.bin']);
    await manager().ensureMirrorApiIndexCurrent();
    writeLibrary([]);
    expect(
      await manager(readOnly: true).ensureMirrorApiIndexCurrent(),
      isFalse,
    );
  });

  test('an index of an earlier version with the old smart-search set holds, '
      'on a locked drive too', () async {
    writeLibrary(['a.bin']);
    await manager().ensureMirrorApiIndexCurrent();
    final file = File(p.join(mirror, MirrorApiIndexWriter.indexFileName));
    final index = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    (index['source'] as Map)['semanticManifest'] = {'size': 1, 'sha256': 'a'};
    file.writeAsStringSync(jsonEncode(index));

    expect(await manager(readOnly: true).ensureMirrorApiIndexCurrent(), isTrue);
  });

  test('no index and a read-only drive: not current', () async {
    writeLibrary([]);
    expect(
      await manager(readOnly: true).ensureMirrorApiIndexCurrent(),
      isFalse,
    );
  });
}
