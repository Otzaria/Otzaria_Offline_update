import 'dart:convert';
import 'dart:io';

import 'package:otzaria_manager/otzaria_manager.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory temp;
  late Map<String, String> environment;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('otzaria-clean-');
    environment = {
      'APPDATA': p.join(temp.path, 'roaming'),
      'LOCALAPPDATA': p.join(temp.path, 'local'),
    };
  });

  tearDown(() => temp.deleteSync(recursive: true));

  File write(String path, [String content = 'x']) => File(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  test('הגיבוי מעתיק נתוני משתמש ומדלג על ספרייה, מטמונים וגיבויים', () async {
    final root = p.join(environment['APPDATA']!, 'otzaria');
    write(p.join(root, 'app_preferences.hive'));
    write(p.join(root, 'databases', 'personal.db'));
    write(p.join(root, 'books', 'book.txt'));
    write(p.join(root, 'index', 'segment'));
    write(p.join(root, 'plugins', 'data', 'index', 'kept'));
    write(p.join(root, 'webview2', 'EBWebView', 'Local Storage', 'data'));
    write(p.join(root, 'webview2', 'EBWebView', 'Cache', 'blob'));
    write(p.join(root, 'backups', 'old.zip'));
    write(p.join(root, 'my-library', 'seforim.db'));
    write(p.join(root, 'library_path.txt'), p.join(root, 'my-library'));

    final target = await OtzariaSettingsBackup.create(environment: environment);

    expect(p.isWithin(p.join(root, 'backups'), target!), isTrue);
    final copied = p.join(target, 'roaming');
    expect(File(p.join(copied, 'app_preferences.hive')).existsSync(), isTrue);
    expect(
        File(p.join(copied, 'databases', 'personal.db')).existsSync(), isTrue);
    for (final skipped in ['books', 'index', 'backups', 'my-library']) {
      expect(Directory(p.join(copied, skipped)).existsSync(), isFalse,
          reason: skipped);
    }
    expect(File(p.join(root, 'app_preferences.hive')).existsSync(), isTrue);
    expect(
        File(p.join(copied, 'plugins', 'data', 'index', 'kept')).existsSync(),
        isTrue);
    final browser = p.join(copied, 'webview2', 'EBWebView');
    expect(File(p.join(browser, 'Local Storage', 'data')).existsSync(), isTrue);
    expect(Directory(p.join(browser, 'Cache')).existsSync(), isFalse);
  });

  test('בלי נתונים קיימים לא נוצרת תיקיית גיבוי', () async {
    expect(
      await OtzariaSettingsBackup.create(environment: environment),
      isNull,
    );
    expect(Directory(environment['APPDATA']!).existsSync(), isFalse);
  });

  String dataRoot() => p.join(environment['APPDATA']!, 'otzaria');

  List<Directory> backups() {
    final dir = Directory(p.join(dataRoot(), 'backups'));
    return dir.existsSync()
        ? dir.listSync().whereType<Directory>().toList()
        : const [];
  }

  Future<Matcher> blockedBy(String link) async => throwsA(
        isA<OtzariaUserError>()
            .having((e) => e.message, 'message', contains(link)),
      );

  group('קישור לתיקייה', () {
    late String outside;

    setUp(() {
      outside = p.join(temp.path, 'outside');
      write(p.join(outside, 'notes.db'));
    });

    Link link(String path) => Link(path)..createSync(outside, recursive: true);

    for (final place in [
      ['databases'],
      ['index'],
      ['webview2', 'EBWebView', 'Cache'],
      ['plugins', 'data', 'deep'],
    ]) {
      test('ב-${place.join('/')} עוצר לפני הגיבוי', () async {
        write(p.join(dataRoot(), 'app_preferences.hive'));
        final path = link(p.joinAll([dataRoot(), ...place])).path;

        await expectLater(
          OtzariaSettingsBackup.create(environment: environment),
          await blockedBy(path),
        );
        expect(backups(), isEmpty);
      });
    }

    test('כשתיקיית הנתונים עצמה היא קישור', () async {
      final path = link(dataRoot()).path;

      await expectLater(
        OtzariaSettingsBackup.create(environment: environment),
        await blockedBy(path),
      );
    });

    test('ב-books, ב-backups ובספרייה המוגנת אינו עוצר', () async {
      write(p.join(dataRoot(), 'app_preferences.hive'));
      link(p.join(dataRoot(), 'books'));
      link(p.join(dataRoot(), 'backups'));
      final library = link(p.join(dataRoot(), 'lib')).path;
      write(p.join(dataRoot(), 'library_path.txt'), library);

      expect(
        await OtzariaSettingsBackup.create(environment: environment),
        isNotNull,
      );
    });

    test('קישור שיעדו חסר אינו עוצר', () async {
      write(p.join(dataRoot(), 'app_preferences.hive'));
      Link(p.join(dataRoot(), 'gone')).createSync(p.join(temp.path, 'no'));

      expect(
        await OtzariaSettingsBackup.create(environment: environment),
        isNotNull,
      );
    });
  }, testOn: '!windows');

  group('הספרייה המוגנת כמו ב-otzaria.iss', () {
    String library(String name) => p.join(dataRoot(), name);

    Future<List<String>> copiedNames() async {
      final target =
          await OtzariaSettingsBackup.create(environment: environment);
      return Directory(p.join(target!, 'roaming'))
          .listSync()
          .map((e) => p.basename(e.path))
          .toList();
    }

    void prefs(Map<String, Object> values) =>
        write(library('shared_preferences.json'), jsonEncode(values));

    setUp(() {
      for (final name in ['a', 'b', 'c']) {
        write(p.join(library(name), 'seforim.db'));
      }
    });

    test('בלי library_path.txt נקראת ההעדפה', () async {
      prefs({'flutter.key-library-path': library('a')});

      expect(await copiedNames(), isNot(contains('a')));
    });

    test('library_path.txt קודם להעדפה', () async {
      write(library('library_path.txt'),
          '\uFEFF${library('b')}${p.separator}\r\n');
      prefs({'key-library-path': library('a')});

      final names = await copiedNames();
      expect(names, contains('a'));
      expect(names, isNot(contains('b')));
    });

    test('ההשוואה אינה תלויה ברישיות', () async {
      write(library('library_path.txt'), library('A'));

      expect(await copiedNames(), isNot(contains('a')));
    });

    test(r'העדפה שמסתיימת ב-\ אינה מגינה, כמו במתקין', () async {
      prefs({'key-library-path': '${library('a')}\\'});

      expect(await copiedNames(), contains('a'));
    });

    test('library_database_path.txt אינו מדולג', () async {
      write(library('library_database_path.txt'), library('c'));

      expect(await copiedNames(), contains('c'));
    });
  });

  test('כשל בהעתקה מוחק את הגיבוי החלקי', () async {
    write(p.join(dataRoot(), 'app_preferences.hive'));
    environment['ProgramData'] = p.join(temp.path, 'common');
    write(p.join(temp.path, 'common', 'otzaria', 'data'));
    // קובץ במקום תיקיית היעד מכשיל את ההעתקה אחרי ש-roaming כבר הועתק.
    final target = p.join(
        dataRoot(), 'backups', 'before-clean-install-2026-01-02T00-00-00-000');
    write(p.join(target, 'common'));

    await expectLater(
      OtzariaSettingsBackup.create(
        environment: environment,
        now: DateTime(2026, 1, 2),
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(backups(), isEmpty);
  });

  group('update(cleanInstall: true)', () {
    late _FakeInstaller installer;
    late List<String> logged;

    OtzariaManager manager() {
      final dataDir = p.join(temp.path, 'drive');
      final mirror = p.join(dataDir, 'mirror', 'app');
      final release = OtzariaRelease(
        tagName: 'v1',
        name: 'v1',
        isPrerelease: false,
        isDraft: false,
        publishedAt: DateTime.utc(2026),
        installerKind: OtzariaInstallerKind.windowsSetupExe,
        installerAssetName: 'setup.exe',
        installerDownloadUrl: 'https://example.invalid/v1',
        installerSizeBytes: 1,
      );
      write(p.join(mirror, 'installers', 'v1', 'setup.exe'));
      write(
        p.join(mirror, 'latest-release.json'),
        jsonEncode({
          'schemaVersion': 3,
          'source': 'github-latest',
          'latest': release.toJson()
            ..['installerPath'] = 'installers/v1/setup.exe',
        }),
      );
      final result = OtzariaManager(
        dataDir: dataDir,
        platform: OtzariaTargetPlatform.windows,
        environment: environment,
        machineArch: OtzariaArch.x64,
        legacyInstallDirs: const [],
        onSettingsBackup: logged.add,
        installer: installer,
      );
      addTearDown(result.dispose);
      return result;
    }

    setUp(() {
      installer = _FakeInstaller(p.join(temp.path, 'cache'));
      logged = [];
    });

    Future<void> run() => manager().update(
          const OtzariaUpdateCheckResult(currentState: null),
          useWizard: true,
          cleanInstall: true,
        );

    test('מגבה, רושם ומריץ אשף נקי על תיקיית ברירת המחדל', () async {
      write(p.join(dataRoot(), 'app_preferences.hive'));

      await run();

      expect(logged.single, backups().single.path);
      expect(installer.cleanInstall, isTrue);
      expect(
        installer.installDir,
        p.join(environment['LOCALAPPDATA']!, 'Programs', 'Otzaria'),
      );
    });

    test('גיבוי שנכשל — שגיאה למשתמש, והאשף לא נפתח', () async {
      write(p.join(dataRoot(), 'app_preferences.hive'));
      write(p.join(dataRoot(), 'backups'));

      await expectLater(run(), throwsA(isA<OtzariaUserError>()));
      expect(installer.cleanInstall, isNull);
    });

    test('קישור בנתונים — האשף לא נפתח', () async {
      final outside = Directory(p.join(temp.path, 'outside'))..createSync();
      Link(p.join(dataRoot(), 'databases'))
          .createSync(outside.path, recursive: true);

      await expectLater(run(), throwsA(isA<OtzariaUserError>()));
      expect(installer.cleanInstall, isNull);
    }, testOn: '!windows');
  });

  // אין דרך להזריק לתהליך, ולכן נבדקים הדגלים עצמם.
  test('האשף הנקי מסמן רק את איפוס ההגדרות ולא נוגע בקיצור הדרך', () {
    expect(OtzariaInstaller.cleanInstallWizardArgs, [
      '/CURRENTUSER',
      '/MERGETASKS=resetsettings',
    ]);
  });
}

class _FakeInstaller extends OtzariaInstaller {
  _FakeInstaller(String cacheDir) : super(cacheDir: cacheDir);

  String? installDir;
  bool? cleanInstall;

  @override
  Future<OtzariaInstallState> installWithWizard({
    required OtzariaRelease release,
    required String installerPath,
    required Future<OtzariaInstallState?> Function(
      bool Function(OtzariaInstallState candidate) accept,
    ) locateInstalled,
    String? installDir,
    bool cleanInstall = false,
    Duration detectTimeout = OtzariaInstaller.wizardDetectTimeout,
    void Function()? onSetupContinuesElsewhere,
    bool Function()? isWaitCancelled,
  }) async {
    this.installDir = installDir;
    this.cleanInstall = cleanInstall;
    return OtzariaInstallState(
      installedTagName: release.tagName,
      installDir: installDir!,
      launchPath: installDir,
    );
  }
}
