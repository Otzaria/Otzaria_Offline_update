// ביטול הורדה מוחק את מה שההורדה הביאה — ולא את מה שכבר היה על הכונן.
// זו ההבחנה היחידה שכל המחלקה קיימת בשבילה, ולכן היא נבדקת מכל הכיוונים.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/services/app_logger.dart';
import 'package:launcher_app/src/services/mirror_download_undo.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tempDir;
  late String mirrorDir;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('undo_test');
    mirrorDir = p.join(tempDir.path, 'mirror', 'library');
    // ה-best-effort של המחלקה כותב ליומן, ובלי אתחול `instance` זורק.
    await AppLogger.init(tempDir.path);
  });

  tearDown(() async {
    await AppLogger.maybeInstance?.flush();
    AppLogger.resetForTest();
    tempDir.deleteSync(recursive: true);
  });

  File file(String relative) => File(p.join(mirrorDir, relative));

  void write(String relative, String content) {
    final f = file(relative);
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  test('נכס שירד בהורדה הזו נמחק, ונכס קודם נשאר', () async {
    write('assets/v1/patch-v1-v2.zst', 'קובץ מהורדה קודמת');

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    write('assets/v2/patch-v2-v3.zst', 'ירד עכשיו');

    await undo.revert();

    expect(file('assets/v1/patch-v1-v2.zst').existsSync(), isTrue);
    expect(file('assets/v2/patch-v2-v3.zst').existsSync(), isFalse);
    // גם התיקייה שההורדה יצרה נעלמת — לא רק הקובץ שבתוכה.
    expect(Directory(p.join(mirrorDir, 'assets', 'v2')).existsSync(), isFalse);
  });

  test('cancel restores the drive while local split parts remain resumable',
      () async {
    write('assets/v1/seforim.db.zst', 'previous database');
    final scratch = Directory(p.join(tempDir.path, 'local', 'library-parts'));
    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    write('assets/v2/seforim.db.zst', 'new database');
    final part =
        File(p.join(scratch.path, 'release', 'seforim.db.zst.part-000'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('downloaded part');
    final resume = File('${part.path}.resume')
      ..writeAsStringSync('resume token');

    await undo.revert();

    expect(file('assets/v1/seforim.db.zst').readAsStringSync(),
        'previous database');
    expect(file('assets/v2/seforim.db.zst').existsSync(), isFalse);
    expect(part.readAsStringSync(), 'downloaded part');
    expect(resume.readAsStringSync(), 'resume token');
  });

  test('תיקייה שלא הייתה כלל לפני ההורדה נמחקת כולה', () async {
    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    write('assets/v3/seforim.db.zst', 'ההורדה הראשונה');

    await undo.revert();

    expect(Directory(mirrorDir).existsSync(), isFalse);
  });

  test('מניפסט שנכתב מחדש חוזר לתוכנו הקודם', () async {
    write('releases.json', '{"releases":["v1"]}');

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    write('releases.json', '{"releases":["v1","v2"]}');
    write('assets/v2/patch-v1-v2.zst', 'ירד עכשיו');

    await undo.revert();

    // המניפסט החדש מתאר נכס שנמחק זה עתה; בלי ההחזרה הזו המחשב הלא-מקוון
    // היה קורא מראה שמצביעה על קובץ שאינו שם.
    expect(file('releases.json').readAsStringSync(), '{"releases":["v1"]}');
  });

  test('נכס חלקי שההורדה המשיכה נחתך חזרה לאורכו, ונשאר לחידוש', () async {
    write('assets/v1/seforim.db.zst', '0123456789');
    write('assets/v1/seforim.db.zst.resume', 'token');

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    file('assets/v1/seforim.db.zst').writeAsStringSync('0123456789abcdefghij');

    await undo.revert();

    final partial = file('assets/v1/seforim.db.zst');
    expect(partial.existsSync(), isTrue);
    expect(partial.readAsStringSync(), '0123456789');
    expect(file('assets/v1/seforim.db.zst.resume').existsSync(), isTrue);
  });

  test('נכס שההורדה מחקה והתחילה מאפס נמחק, ולא נשאר תחת המניפסט הישן',
      () async {
    write('releases.json', '{"releases":["v1"]}');
    write('assets/v1/seforim.db.zst', 'הנכס השלם הקודם');
    write('assets/v1/seforim.db.zst.resume', '{"token":"111"}');

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    // אי-התאמת טוקן: ההורדה מוחקת את הקיים וכותבת נכס חדש מאפס.
    file('assets/v1/seforim.db.zst').deleteSync();
    write('assets/v1/seforim.db.zst', 'חלקי');
    write('assets/v1/seforim.db.zst.resume', '{"token":"222"}');
    write('releases.json', '{"releases":["v1","v2"]}');

    await undo.revert();

    expect(file('assets/v1/seforim.db.zst').existsSync(), isFalse);
    // המניפסט וקובץ הצד חוזרים לתוכנם, כדי שלא יעידו על נכס שאינו שם.
    expect(file('releases.json').readAsStringSync(), '{"releases":["v1"]}');
    expect(file('assets/v1/seforim.db.zst.resume').readAsStringSync(),
        '{"token":"111"}');
  });

  test('קובץ צד שההורדה כתבה מחדש חוזר לתוכנו, ולא נחתך ל-JSON קטוע', () async {
    write('assets/v1/seforim.db.zst', '0123456789');
    write('assets/v1/seforim.db.zst.resume', '{"token":"111","etag":"a"}');

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    file('assets/v1/seforim.db.zst').writeAsStringSync('0123456789abc');
    write('assets/v1/seforim.db.zst.resume', '{"token":"111"}');

    await undo.revert();

    expect(file('assets/v1/seforim.db.zst.resume').readAsStringSync(),
        '{"token":"111","etag":"a"}');
  });

  test('הורדה בטווחים: הטווחים נחתכים וקובץ המצב חוזר לתוכנו', () async {
    const state = '{"token":"111","bounds":[0,10,20],"assembled":1}';
    write('assets/v1/seforim.db.zst', '01234');
    write('assets/v1/seforim.db.zst.seg-1', 'abc');
    write('assets/v1/seforim.db.zst.segments', state);

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    file('assets/v1/seforim.db.zst').writeAsStringSync('0123456789');
    file('assets/v1/seforim.db.zst.seg-1').writeAsStringSync('abcdefg');
    write('assets/v1/seforim.db.zst.segments',
        '{"token":"111","bounds":[0,10,20],"assembled":1,"etag":"x"}');
    write('assets/v1/seforim.db.zst.seg-2', 'new');

    await undo.revert();

    expect(file('assets/v1/seforim.db.zst').readAsStringSync(), '01234');
    expect(file('assets/v1/seforim.db.zst.seg-1').readAsStringSync(), 'abc');
    expect(file('assets/v1/seforim.db.zst.segments').readAsStringSync(), state);
    expect(file('assets/v1/seforim.db.zst.seg-2').existsSync(), isFalse);
  });

  test('טווחים שההורדה צירפה ומחקה אינם משאירים את המראה בלי החזרה', () async {
    const state = '{"token":"111","bounds":[0,10,20],"assembled":1}';
    write('releases.json', '{"releases":["v1"]}');
    write('assets/v1/seforim.db.zst', '01234');
    write('assets/v1/seforim.db.zst.seg-1', 'abc');
    write('assets/v1/seforim.db.zst.segments', state);
    write('assets/v1/seforim.db.zst.lock', '');
    write('assets/v1/seforim.db.zst.resume', '111\n"etag"');

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    // ההורדה הושלמה: הטווחים צורפו ונמחקו, וגם מצבם והנעילה.
    file('assets/v1/seforim.db.zst').writeAsStringSync('0123456789abcdefghij');
    file('assets/v1/seforim.db.zst.seg-1').deleteSync();
    file('assets/v1/seforim.db.zst.segments').deleteSync();
    file('assets/v1/seforim.db.zst.lock').deleteSync();
    write('assets/v2/patch-v1-v2.zst', 'ירד עכשיו');
    write('releases.json', '{"releases":["v1","v2"]}');

    await undo.revert();

    expect(file('assets/v2/patch-v1-v2.zst').existsSync(), isFalse);
    expect(file('releases.json').readAsStringSync(), '{"releases":["v1"]}');
    expect(file('assets/v1/seforim.db.zst').readAsStringSync(),
        '0123456789abcdefghij');
    expect(file('assets/v1/seforim.db.zst.segments').existsSync(), isFalse);
    expect(file('assets/v1/seforim.db.zst.seg-1').existsSync(), isFalse);
  });

  test('כמה תיקיות מראה מנוקות באותו ביטול', () async {
    final companionsDir = p.join(tempDir.path, 'mirror', 'companions');
    Directory(companionsDir).createSync(recursive: true);
    write('releases.json', '{}');

    final undo = await MirrorDownloadUndo.capture([mirrorDir, companionsDir]);
    write('assets/v9/patch.zst', 'ירד עכשיו');
    File(p.join(companionsDir, 'lexical.db')).writeAsStringSync('ירד עכשיו');

    await undo.revert();

    expect(file('releases.json').existsSync(), isTrue);
    expect(file('assets/v9/patch.zst').existsSync(), isFalse);
    expect(File(p.join(companionsDir, 'lexical.db')).existsSync(), isFalse);
    // התיקייה עצמה כן הייתה שם לפני ההורדה, ולכן נשארת.
    expect(Directory(companionsDir).existsSync(), isTrue);
  });

  test('a root whose download already pruned old files is kept as committed',
      () async {
    final pluginsDir = p.join(tempDir.path, 'mirror', 'plugins');
    write('releases.json', '{"releases":["v1"]}');
    write('assets/v1/seforim.db.zst', 'old full DB');
    File(p.join(pluginsDir, 'catalog.json'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"plugins":["a"]}');

    final undo = await MirrorDownloadUndo.capture([mirrorDir, pluginsDir]);
    // Library step finished: new asset, new manifest, old asset pruned.
    write('assets/v2/seforim.db.zst', 'new full DB');
    write('releases.json', '{"releases":["v2"]}');
    file('assets/v1/seforim.db.zst').deleteSync();
    // Cancelled mid plugin sync: only partial writes, nothing deleted.
    File(p.join(pluginsDir, 'catalog.json'))
        .writeAsStringSync('{"plugins":["a","b"]}');
    File(p.join(pluginsDir, 'files', 'b', 'plugin-1.otzplugin'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('partial');

    await undo.revert();

    // The old asset cannot be restored, so the new state must stay intact.
    expect(file('releases.json').readAsStringSync(), '{"releases":["v2"]}');
    expect(file('assets/v2/seforim.db.zst').existsSync(), isTrue);
    expect(File(p.join(pluginsDir, 'catalog.json')).readAsStringSync(),
        '{"plugins":["a"]}');
    expect(Directory(p.join(pluginsDir, 'files')).existsSync(), isFalse);
  });

  test('a captured partial deleted by an unfinished step keeps the root',
      () async {
    write('releases.json', '{"releases":["v1"]}');
    write('assets/v1/patch-v1-v2.zst', 'old patch');
    write('assets/v2/seforim.db.zst', 'stale partial');

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    // Trade-off: the stale partial is gone and cannot be restored, so the root
    // is kept as is, including the new partial written after it.
    file('assets/v2/seforim.db.zst').deleteSync();
    write('assets/v2/seforim.db.zst.part', 'new partial');

    await undo.revert();

    expect(file('releases.json').readAsStringSync(), '{"releases":["v1"]}');
    expect(file('assets/v1/patch-v1-v2.zst').existsSync(), isTrue);
    expect(file('assets/v2/seforim.db.zst.part').existsSync(), isTrue);
  });

  test('a split-DB rejection recorded during the download survives a cancel',
      () async {
    write('releases.json', '{"releases":["v4"]}');
    write('assets/v4/seforim.db.zst', 'carrier');

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    write('rejected-split-archives.json', '["abc:def"]');
    write('assets/v6/seforim.db.zst', 'replacement partial');
    write('releases.json', '{"releases":["v4","v6"]}');

    await undo.revert();

    expect(
        file('rejected-split-archives.json').readAsStringSync(), '["abc:def"]');
    expect(file('assets/v6/seforim.db.zst').existsSync(), isFalse);
    expect(file('releases.json').readAsStringSync(), '{"releases":["v4"]}');
  });

  test('a rewritten rejection record keeps its new content on cancel',
      () async {
    write('rejected-split-archives.json', '["old"]');

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    write('rejected-split-archives.json', '["new","old"]');

    await undo.revert();

    expect(file('rejected-split-archives.json').readAsStringSync(),
        '["new","old"]');
  });

  test('a fresh mirror keeps only the rejection record on cancel', () async {
    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    write('assets/v5/seforim.db.zst.parts/seforim.db.zst.part-000', 'part');
    write('rejected-split-archives.json', '["abc:def"]');
    write('assets/v4/seforim.db.zst', 'replacement partial');

    await undo.revert();

    expect(
        file('rejected-split-archives.json').readAsStringSync(), '["abc:def"]');
    expect(Directory(p.join(mirrorDir, 'assets')).existsSync(), isFalse);
    expect(
        Directory(mirrorDir).listSync().map((e) => p.basename(e.path)).toList(),
        ['rejected-split-archives.json']);
  });

  test('ביטול שלא הביא כלום אינו נוגע בדבר', () async {
    write('releases.json', '{"releases":["v1"]}');
    write('assets/v1/patch.zst', 'קובץ קודם');

    final undo = await MirrorDownloadUndo.capture([mirrorDir]);
    await undo.revert();

    expect(file('releases.json').readAsStringSync(), '{"releases":["v1"]}');
    expect(file('assets/v1/patch.zst').readAsStringSync(), 'קובץ קודם');
  });
}
