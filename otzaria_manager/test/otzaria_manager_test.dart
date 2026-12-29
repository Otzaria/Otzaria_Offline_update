import 'dart:convert';
import 'dart:io';

import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/sandbox.dart';

/// exe של מערכת עם version resource — התחליף ל-otzaria.exe אמיתי בבדיקות
/// הזיהוי האוטומטי (בלי version resource הזיהוי מחזיר null בכוונה).
const String _systemExe = r'C:\Windows\System32\notepad.exe';

const String _installerBytes = 'installer';

OtzariaRelease _release(String tag, {required bool isPrerelease}) =>
    OtzariaRelease(
      tagName: tag,
      name: 'Otzaria $tag',
      isPrerelease: isPrerelease,
      isDraft: false,
      publishedAt: DateTime.utc(2026, 1, 1),
      installerKind: OtzariaInstallerKind.windowsSetupExe,
      installerAssetName: 'otzaria-$tag-windows.exe',
      installerDownloadUrl: 'https://example.invalid/$tag',
      installerSizeBytes: _installerBytes.length,
    );

void main() {
  sandboxRealDataRoot();

  late Directory dataDir;

  setUp(() async {
    dataDir = await Directory.systemTemp.createTemp('otzaria-manager-test-');
  });

  // סורק או אינדקס של Windows מחזיק לרגע קובץ בתיקייה (errno 32) — ניסיון חוזר.
  tearDown(() async {
    for (var attempt = 1;; attempt++) {
      try {
        if (await dataDir.exists()) await dataDir.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt == 5) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 200 * attempt));
      }
    }
  });

  String mirrorDir() => p.join(dataDir.path, 'mirror', 'app');

  /// כותב מראה מוכנה בדיוק במבנה ש-`sync()` מייצר: מטא־דאטה בשורש
  /// וקובצי ההתקנה תחת `installers/<tag>/`.
  Future<void> writeMirror({
    OtzariaRelease? stable,
    OtzariaRelease? prerelease,
  }) async {
    Future<Map<String, dynamic>> entry(OtzariaRelease release) async {
      final dir = Directory(p.join(mirrorDir(), 'installers', release.tagName));
      await dir.create(recursive: true);
      await File(p.join(dir.path, release.installerAssetName))
          .writeAsString(_installerBytes);
      return release.toJson()
        ..['installerPath'] =
            'installers/${release.tagName}/${release.installerAssetName}';
    }

    final json = <String, dynamic>{
      'schemaVersion': 3,
      'source': 'github-latest',
      if (stable != null) 'latest': await entry(stable),
      if (prerelease != null) 'prerelease': await entry(prerelease),
    };
    await Directory(mirrorDir()).create(recursive: true);
    await File(p.join(mirrorDir(), 'latest-release.json'))
        .writeAsString(jsonEncode(json));
  }

  /// [runningOtzariaPath] מדמה "אוצריא רצה כרגע מהנתיב הזה". כל מקור אמיתי
  /// (תהליך, רג'יסטרי, התיקייה הישנה, הפעלה) מוחלף, כדי שהבדיקה לא תגיע
  /// לאוצריא שמותקנת במכונת המפתח.
  OtzariaManager managerFor({
    Map<String, String> environment = const {},
    String? runningOtzariaPath,
    List<String> registeredInstallDirs = const [],
    OtzariaTargetPlatform platform = OtzariaTargetPlatform.windows,
    InstalledVersionReader? versionReader,
    List<String> legacyInstallDirs = const [],
    String? stateDir,
    void Function(FileSystemException error)? onStateNotSaved,
  }) {
    final manager = OtzariaManager(
      dataDir: dataDir.path,
      stateDir: stateDir,
      onStateNotSaved: onStateNotSaved,
      platform: platform,
      versionReader: versionReader,
      environment: environment,
      runningLocator: _FakeRunningLocator(runningOtzariaPath),
      installRegistry: _FakeInstallRegistry(registeredInstallDirs),
      launcher: _RecordingLauncher(),
      legacyInstallDirs: legacyInstallDirs,
    );
    addTearDown(manager.dispose);
    return manager;
  }

  // הלאנצ'ר רץ מכונן נייד, ולכן `dataDir` יושבת על הכונן. התקנה לשם
  // פירושה שכל אוצריא נוסעת עם הכונן ונעלמת מהמחשב ברגע שהוא נשלף.
  group('לאן מתקינים כשאין עדיין התקנה', () {
    test('ווינדוס: ברירת המחדל של המתקין עצמו, לא תיקיית הלאנצ׳ר', () async {
      final localAppData = p.join(dataDir.path, 'env', 'LocalAppData');

      final target = await managerFor(
        environment: {'LOCALAPPDATA': localAppData},
      ).resolveDefaultInstallDir();

      expect(target, p.join(localAppData, 'Programs', 'Otzaria'));
    });

    test('ווינדוס: בלי LOCALAPPDATA נופלים ל-ProgramFiles, לא לכונן', () async {
      final programFiles = p.join(dataDir.path, 'env', 'ProgramFiles');

      final target = await managerFor(
        environment: {'ProgramFiles': programFiles},
      ).resolveDefaultInstallDir();

      expect(target, p.join(programFiles, 'Otzaria'));
    });

    test('macOS: תיקיית האפליקציות — הראשית או זו של המשתמש', () async {
      final home = p.join(dataDir.path, 'home');

      final target = await managerFor(
        platform: OtzariaTargetPlatform.macos,
        environment: {'HOME': home},
      ).resolveDefaultInstallDir();

      // איזו מהשתיים תלוי בהרשאות המכונה שמריצה את הבדיקה; שתיהן תקינות.
      expect(target, anyOf('/Applications', p.join(home, 'Applications')));
    });

    // הבדיקה שהבאג עצמו נכשל בה: היעד לעולם אינו בתוך תיקיית הנתונים של
    // הלאנצ'ר, בשום פלטפורמה ובשום מצב סביבה.
    test('בשום מקרה לא בתוך תיקיית הנתונים של הלאנצ׳ר', () async {
      for (final platform in OtzariaTargetPlatform.values) {
        for (final environment in [
          const <String, String>{},
          {'LOCALAPPDATA': p.join(dataDir.path, 'l')},
          {'ProgramFiles': p.join(dataDir.path, 'pf')},
          {'HOME': p.join(dataDir.path, 'h')},
        ]) {
          final target = await managerFor(
            platform: platform,
            environment: environment,
          ).resolveDefaultInstallDir();

          expect(
            p.equals(target, p.join(dataDir.path, 'otzaria-app')),
            isFalse,
            reason: '$platform / $environment → $target',
          );
        }
      }
    });
  });

  group('checkForUpdate — מהמראה בלבד', () {
    // הלב של המצב האופליין: החלפת ערוץ בוחרת את קובץ ההתקנה השני שכבר
    // יושב על הכונן — בלי שום פנייה לרשת.

    // כשאין release יציב כלל — ה-pre-release הוא הגרסה היחידה, והתווית
    // אומרת בדיוק את זה (לא נפילה שקטה).

    test('מצב שמור מחובר לתוצאה, ותג זהה אינו עדכון', () async {
      await writeMirror(stable: _release('0.9.96+736', isPrerelease: false));
      final manager = managerFor();
      // ההתקנה חייבת להיות קיימת בפועל, אחרת ה-state נפסל באימות.
      final dir = Directory(p.join(dataDir.path, 'Otzaria'))
        ..createSync(recursive: true);
      final exe = p.join(dir.path, 'otzaria.exe');
      File(exe).writeAsStringSync('exe מדומה');
      final detected = OtzariaInstallState(
        installedTagName: '0.9.96',
        installDir: dir.path,
        launchPath: exe,
      );

      await manager.adoptExistingInstall(detected);
      final check = await manager.checkForUpdate();

      expect(check.currentState, detected);
      // 0.9.96 מול 0.9.96+736 — הנרמול מונע את העדכון הפנטומי.
      expect(check.updateAvailable, isFalse);
    });
  });

  // הבאג מ-issue #19: קובץ ה-state יושב ב-OtzariaData שעל הכונן הנייד, ולכן
  // "מותקנת גרסה X" שנרשם במחשב אחד הגיע גם למחשבים שאין בהם אוצריא כלל —
  // והלאנצ'ר הכריז שם "אוצריא מעודכנת" וסירב להתקין.
  group('אימות ה-state השמור מול הדיסק של המחשב הזה', () {
    /// כותב state ידנית, בדיוק כמו קובץ שנסע על הכונן ממחשב אחר.
    Future<void> writeState(OtzariaInstallState state) async {
      await File(p.join(dataDir.path, 'otzaria_install_state.json'))
          .writeAsString(jsonEncode(state.toJson()));
    }

    test('state שנתיב ההתקנה שלו אינו קיים כאן נפסל, וההתקנה מוצעת', () async {
      await writeMirror(stable: _release('0.9.96', isPrerelease: false));
      await writeState(OtzariaInstallState(
        installedTagName: '0.9.96',
        installDir: p.join(dataDir.path, 'מחשב אחר'),
        launchPath: p.join(dataDir.path, 'מחשב אחר', 'otzaria.exe'),
      ));

      final check = await managerFor().checkForUpdate();

      expect(check.currentState, isNull);
      expect(check.updateAvailable, isTrue);
    });

    test('הפעלה מסרבת ל-state שההתקנה שלו אינה במחשב הזה', () async {
      await writeState(OtzariaInstallState(
        installedTagName: '0.9.96',
        installDir: p.join(dataDir.path, 'מחשב אחר'),
        launchPath: p.join(dataDir.path, 'מחשב אחר', 'otzaria.exe'),
      ));

      expect(
        managerFor().launch,
        throwsA(
          isA<StateError>().having((e) => e.message, 'message',
              AppL10n.strings.appDomain.noOtzariaInstallFound),
        ),
      );
    });

    test('state תקף נשמר — אין פסילה גורפת', () async {
      final dir = Directory(p.join(dataDir.path, 'קיימת'))
        ..createSync(recursive: true);
      final exe = p.join(dir.path, 'otzaria.exe');
      File(exe).writeAsStringSync('exe מדומה');
      await writeState(OtzariaInstallState(
        installedTagName: '0.9.90',
        installDir: dir.path,
        launchPath: exe,
      ));

      final check = await managerFor().checkForUpdate();

      expect(check.currentState!.launchPath, exe);
      // אין version resource בקובץ הזה, ולכן התג השמור נשאר על מקומו.
      expect(check.currentState!.installedTagName, '0.9.90');
    });

    test('state שנשמר על העתק של הלאנצ׳ר עצמו אינו נחשב התקנה', () async {
      final dir = Directory(p.join(dataDir.path, 'קיימת'))
        ..createSync(recursive: true);
      final exe = p.join(dir.path, 'עדכוני אוצריא - מנוע חדש.exe');
      File(exe).writeAsStringSync('exe מדומה');
      await writeState(OtzariaInstallState(
        installedTagName: '0.29',
        installDir: dir.path,
        launchPath: exe,
      ));

      final check = await managerFor().checkForUpdate();

      expect(check.currentState, isNull);
    });

    // ההתקנה קיימת, אבל הגרסה על הדיסק אינה מה שאנחנו "זוכרים" — למשל
    // משתמש שעדכן את אוצריא במתקין שלה עצמה.
    test(
      'גרסה שהתחלפה על הדיסק גוברת על התג השמור, ונכתבת בחזרה',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final dir = Directory(p.join(dataDir.path, 'עודכנה מבחוץ'))
          ..createSync(recursive: true);
        final exe = p.join(dir.path, 'otzaria.exe');
        await File(_systemExe).copy(exe);
        await writeState(OtzariaInstallState(
          installedTagName: '0.0.1',
          installDir: dir.path,
          launchPath: exe,
        ));

        final check = await managerFor().checkForUpdate();
        final onDisk = check.currentState!.installedTagName;
        expect(onDisk, isNot('0.0.1'));

        // הבדיקה הבאה כבר קוראת את התג המעודכן מהקובץ.
        final stateFile =
            File(p.join(dataDir.path, 'otzaria_install_state.json'));
        expect(stateFile.readAsStringSync(), contains(onDisk));
      },
      testOn: 'windows',
    );

    // דיווח מהשטח: אוצריא שהותקנה דרך הלאנצ'ר הוכרזה מיד "מותקנת גרסה
    // חדשה יותר". ה-build שמוטבע ב-exe (`0.9.97+99702`) הוא ספירה אחרת
    // לגמרי מזו שבתג הגיטהאב (`0.9.97+740`), וההשוואה ביניהם תמיד נטתה
    // לטובת המותקן.
    test(
      'ה-build שב-exe אינו דורס את תג הגיטהאב השמור',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final dir = Directory(p.join(dataDir.path, 'הותקנה מהלאנצ׳ר'))
          ..createSync(recursive: true);
        final exe = p.join(dir.path, 'otzaria.exe');
        await File(_systemExe).copy(exe);

        final onDisk = const WindowsExeVersionReader().readVersion(exe)!;
        final version = OtzariaUpdateCheckResult.normalizeVersion(onDisk);
        final tag = '$version+740';
        await writeMirror(stable: _release(tag, isPrerelease: false));
        await writeState(OtzariaInstallState(
          installedTagName: tag,
          installDir: dir.path,
          launchPath: exe,
        ));

        final check = await managerFor().checkForUpdate();

        expect(check.currentState!.installedTagName, tag);
        expect(check.installedIsNewer, isFalse);
        expect(check.updateAvailable, isFalse);
        // הגרסה שנקראה נחתמת כטביעת אצבע, כדי שהבדיקה הבאה תדע אם הקובץ
        // עצמו התחלף.
        expect(check.currentState!.appVersion, onDisk);
      },
      testOn: 'windows',
    );

    // קובץ ה-state נוסע על הכונן: ההתקנה במחשב הבא עשויה לשאת את אותו
    // מספר גרסה ולהיות קובץ אחר לגמרי, ואז התג השמור אינו מתאר אותה.
    test(
      'exe שאינו זה שנחתם מחליף את התג השמור',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final dir = Directory(p.join(dataDir.path, 'מחשב אחר, אותה גרסה'))
          ..createSync(recursive: true);
        final exe = p.join(dir.path, 'otzaria.exe');
        await File(_systemExe).copy(exe);

        final onDisk = const WindowsExeVersionReader().readVersion(exe)!;
        final version = OtzariaUpdateCheckResult.normalizeVersion(onDisk);
        await writeState(OtzariaInstallState(
          installedTagName: '$version+740',
          installDir: dir.path,
          launchPath: exe,
          appVersion: '$version+99999',
        ));

        final check = await managerFor().checkForUpdate();

        expect(check.currentState!.installedTagName, version);
        expect(check.currentState!.appVersion, onDisk);
      },
      testOn: 'windows',
    );
  });

  group('hotfix tags whose exe reports only major.minor.patch', () {
    void writeApp(String appPath, String version, {String? build}) {
      final contents = Directory(p.join(appPath, 'Contents'))
        ..createSync(recursive: true);
      File(p.join(contents.path, 'Info.plist')).writeAsStringSync('''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>com.example.otzaria</string>
  <key>CFBundleShortVersionString</key>
  <string>$version</string>
${build == null ? '' : '<key>CFBundleVersion</key><string>$build</string>'}
</dict>
</plist>
''');
    }

    test(
      'installing 0.9.97.2+800 over an exe reporting 0.9.97 stays up to date',
      () async {
        const tag = '0.9.97.2+800';
        final source = p.join(dataDir.path, 'source');
        writeApp(p.join(source, 'Otzaria.app'), '0.9.97');
        final zip = p.join(dataDir.path, 'otzaria-macos.zip');
        final zipped = Process.runSync('/usr/bin/ditto', [
          '-c',
          '-k',
          '--keepParent',
          p.join(source, 'Otzaria.app'),
          zip,
        ]);
        expect(zipped.exitCode, 0, reason: '${zipped.stderr}');

        final release = OtzariaRelease(
          tagName: tag,
          name: 'Otzaria $tag',
          isPrerelease: false,
          isDraft: false,
          publishedAt: DateTime.utc(2026, 1, 1),
          installerKind: OtzariaInstallerKind.macAppZip,
          installerAssetName: 'otzaria-macos.zip',
          installerDownloadUrl: 'https://example.invalid/$tag',
          installerSizeBytes: File(zip).lengthSync(),
        );
        final installerDir = Directory(p.join(mirrorDir(), 'installers', tag))
          ..createSync(recursive: true);
        File(zip).copySync(p.join(installerDir.path, 'otzaria-macos.zip'));
        File(p.join(mirrorDir(), 'latest-release.json'))
            .writeAsStringSync(jsonEncode({
          'schemaVersion': 3,
          'source': 'github-latest',
          'latest': release.toJson()
            ..['installerPath'] = 'installers/$tag/otzaria-macos.zip',
        }));

        final installDir = p.join(dataDir.path, 'Applications');
        final launchPath = p.join(installDir, 'Otzaria.app');
        writeApp(launchPath, '0.9.96');
        File(p.join(dataDir.path, 'otzaria_install_state.json'))
            .writeAsStringSync(jsonEncode(OtzariaInstallState(
          installedTagName: '0.9.96+736',
          installDir: installDir,
          launchPath: launchPath,
          appVersion: '0.9.96',
        ).toJson()));

        final manager = managerFor(
          platform: OtzariaTargetPlatform.macos,
          environment: {'HOME': p.join(dataDir.path, 'home')},
        );
        final before = await manager.checkForUpdate();
        expect(before.updateAvailable, isTrue);

        final installed = await manager.update(before);
        expect(installed.installedTagName, tag);

        for (var i = 0; i < 2; i++) {
          final check = await manager.checkForUpdate();
          expect(check.currentState!.installedTagName, tag);
          expect(check.currentState!.appVersion, isNull);
          expect(check.installedIsNewer, isFalse);
          expect(check.updateAvailable, isFalse);
        }
      },
      testOn: 'mac-os',
    );

    test(
      'a stored hotfix tag without fingerprint survives the exe version',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final dir = Directory(p.join(dataDir.path, 'hotfix'))
          ..createSync(recursive: true);
        final exe = p.join(dir.path, 'otzaria.exe');
        await File(_systemExe).copy(exe);

        final onDisk = const WindowsExeVersionReader().readVersion(exe)!;
        final base = RegExp(r'^\d+\.\d+\.\d+')
            .firstMatch(OtzariaUpdateCheckResult.normalizeVersion(onDisk))!
            .group(0)!;
        final tag = '$base.99999+800';
        await writeMirror(stable: _release(tag, isPrerelease: false));
        File(p.join(dataDir.path, 'otzaria_install_state.json'))
            .writeAsStringSync(jsonEncode(OtzariaInstallState(
          installedTagName: tag,
          installDir: dir.path,
          launchPath: exe,
        ).toJson()));

        final check = await managerFor().checkForUpdate();

        expect(check.currentState!.installedTagName, tag);
        expect(check.currentState!.appVersion, isNull);
        expect(check.updateAvailable, isFalse);
      },
      testOn: 'windows',
    );

    test(
      'an exe read before a relaunched installer finishes is not locked in',
      () async {
        const tag = '0.9.97.2+800';
        await writeMirror(stable: _release(tag, isPrerelease: false));
        final installDir = p.join(dataDir.path, 'Applications');
        final launchPath = p.join(installDir, 'Otzaria.app');
        writeApp(launchPath, '0.9.97', build: '99700');
        final statePath = p.join(dataDir.path, 'otzaria_install_state.json');
        File(statePath).writeAsStringSync(jsonEncode(OtzariaInstallState(
          installedTagName: tag,
          installDir: installDir,
          launchPath: launchPath,
        ).toJson()));

        final manager = managerFor(
          platform: OtzariaTargetPlatform.macos,
          environment: {'HOME': p.join(dataDir.path, 'home')},
          versionReader: const _PlistVersionReader(),
        );
        final during = await manager.checkForUpdate();
        expect(during.updateAvailable, isFalse);
        expect(during.currentState!.appVersion, isNull);

        writeApp(launchPath, '0.9.97', build: '99702');

        for (var i = 0; i < 2; i++) {
          final check = await manager.checkForUpdate();
          expect(check.currentState!.installedTagName, tag);
          expect(check.updateAvailable, isFalse);
          expect(check.installedIsNewer, isFalse);
        }
        final saved = jsonDecode(File(statePath).readAsStringSync())
            as Map<String, dynamic>;
        expect(saved['installedTagName'], tag);
        expect(saved['appVersion'], '0.9.97+99702');
      },
    );
  });

  group('update / launch ללא מראה או ללא התקנה', () {
    test('update זורק את הודעת ה-l10n כשאין מה להתקין', () async {
      final manager = managerFor();
      final check = await manager.checkForUpdate();

      expect(
        () => manager.update(check),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message',
              AppL10n.strings.appDomain.mirrorEmptyRunDownload),
        ),
      );
    });

    test('launch זורק כשלא נמצאה שום התקנה', () async {
      expect(
        managerFor().launch,
        throwsA(
          isA<StateError>().having((e) => e.message, 'message',
              AppL10n.strings.appDomain.noOtzariaInstallFound),
        ),
      );
    });

    // הבאג: הזיהוי לפי הרג'יסטרי אינו נשמר ב-state (בכוונה), ולכן launch
    // שקרא מה-state בלבד סירב להפעיל התקנה שהוא עצמו הציג.
    test(
      'launch מפעיל התקנה שזוהתה ברג׳יסטרי, בלי שאומצה',
      () async {
        final dir = Directory(p.join(dataDir.path, 'registered'))
          ..createSync(recursive: true);
        final exe = p.join(dir.path, 'otzaria.exe');
        File(_systemExe).copySync(exe);
        final launcher = _RecordingLauncher();

        final manager = OtzariaManager(
          dataDir: dataDir.path,
          platform: OtzariaTargetPlatform.windows,
          environment: const {},
          runningLocator: _FakeRunningLocator(null),
          installRegistry: _FakeInstallRegistry([dir.path]),
          launcher: launcher,
        );
        addTearDown(manager.dispose);

        final check = await manager.checkForUpdate();
        await manager.launch();

        expect(check.currentState!.launchPath, exe);
        expect(launcher.launched, [exe]);
        // הפעלה רגילה אינה מוסרת קישור עומק.
        expect(launcher.uris, [null]);
      },
      testOn: 'windows',
    );

    // בקשת עדכון האינדקס נמסרת לאותו קובץ הרצה כארגומנט, ולא דרך מטפל
    // הפרוטוקול — כך היא עובדת גם בהתקנה ניידת, שאינה רושמת את הסכימה.
    test(
      'requestLibraryReindex מוסר את קישור העומק לקובץ ההרצה',
      () async {
        final dir = Directory(p.join(dataDir.path, 'reindex'))
          ..createSync(recursive: true);
        final exe = p.join(dir.path, 'otzaria.exe');
        File(_systemExe).copySync(exe);
        final launcher = _RecordingLauncher();

        final manager = OtzariaManager(
          dataDir: dataDir.path,
          platform: OtzariaTargetPlatform.windows,
          environment: const {},
          runningLocator: _FakeRunningLocator(null),
          installRegistry: _FakeInstallRegistry([dir.path]),
          launcher: launcher,
        );
        addTearDown(manager.dispose);

        await manager.checkForUpdate();
        await manager.requestLibraryReindex();

        expect(launcher.launched, [exe]);
        expect(launcher.uris, [OtzariaDeepLinks.libraryReindex]);
      },
      testOn: 'windows',
    );

    // בלי התקנה מזוהה אין למי למסור את הבקשה — אותה שגיאה כמו בהפעלה.
    test('requestLibraryReindex זורק כשלא זוהתה התקנה', () {
      expect(
        managerFor().requestLibraryReindex,
        throwsA(
          isA<StateError>().having((e) => e.message, 'message',
              AppL10n.strings.appDomain.noOtzariaInstallFound),
        ),
      );
    });

    // המתקינים הישנים כתבו C: קבוע, גם כשכונן המערכת אחר.
    test('התיקייה הישנה היא C:\\אוצריא, ורק כשבסביבה יש SystemDrive', () {
      expect(
        OtzariaManager.legacyWindowsInstallDirsFor(const {'SystemDrive': 'D:'}),
        [r'C:\אוצריא'],
      );
      expect(OtzariaManager.legacyWindowsInstallDirsFor(const {}), isEmpty);
    });

    // הנתיב אינו קיים: בלי השומר הייתה כאן שגיאת "קובץ חסר", לא AssertionError.
    test('בבדיקות אין הפעלה או סגירה של אוצריא אמיתית', () async {
      await expectLater(
        const OtzariaLauncher().launch(r'C:\no-such-otzaria-dir\otzaria.exe'),
        throwsA(isA<AssertionError>()),
      );
      expect(
          OtzariaProcessCloser.debugCloseGuard, throwsA(isA<AssertionError>()));
    });
  });

  group('detectExistingInstall', () {
    test('null בתיקייה שאינה קיימת ובתיקייה ריקה', () async {
      final manager = managerFor();

      expect(
        await manager.detectExistingInstall(
            customDir: p.join(dataDir.path, 'nope')),
        isNull,
      );
      expect(
        await manager.detectExistingInstall(customDir: dataDir.path),
        isNull,
      );
    });

    test(
      'exe בלי version resource אינו נחשב התקנה של אוצריא',
      () async {
        final dir = Directory(p.join(dataDir.path, 'fake'))
          ..createSync(recursive: true);
        File(p.join(dir.path, 'otzaria.exe')).writeAsStringSync('לא exe');

        expect(
          await managerFor().detectExistingInstall(customDir: dir.path),
          isNull,
        );
      },
      testOn: 'windows',
    );

    test(
      'קורא את הגרסה מתוך ההתקנה עצמה, ולא ממה שהלאנצ׳ר זוכר',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final dir = Directory(p.join(dataDir.path, 'real'))
          ..createSync(recursive: true);
        final exe = p.join(dir.path, 'otzaria.exe');
        await File(_systemExe).copy(exe);

        final detected =
            await managerFor().detectExistingInstall(customDir: dir.path);

        expect(detected, isNotNull);
        expect(detected!.installDir, dir.path);
        expect(detected.launchPath, exe);
        expect(detected.installedTagName, isNotEmpty);
      },
      testOn: 'windows',
    );

    test(
      'macOS: חבילה זרה בתיקייה משותפת נבדקת לפי FlutterMacOS.framework '
      'לפני plutil',
      () async {
        final shared = Directory(p.join(dataDir.path, 'Applications'))
          ..createSync(recursive: true);
        final bundle = p.join(shared.path, 'Library Reader.app');
        Directory(p.join(bundle, 'Contents')).createSync(recursive: true);
        File(p.join(bundle, 'Contents', 'Info.plist')).writeAsStringSync('''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>com.example.otzaria</string>
  <key>CFBundleShortVersionString</key>
  <string>0.9.96</string>
</dict>
</plist>
''');
        final manager = managerFor(platform: OtzariaTargetPlatform.macos);

        expect(
          await manager.detectExistingInstall(
            customDir: shared.path,
            isSharedDir: true,
          ),
          isNull,
        );

        Directory(p.join(
          bundle,
          'Contents',
          'Frameworks',
          'FlutterMacOS.framework',
        )).createSync(recursive: true);

        final detected = await manager.detectExistingInstall(
          customDir: shared.path,
          isSharedDir: true,
        );
        expect(detected?.launchPath, bundle);
        expect(detected?.installedTagName, '0.9.96');
      },
      testOn: 'mac-os',
    );
  });

  // הזיהוי שמכסה את המשתמש שהתקין את אוצריא במקום שאינו ברשימה: כל עוד
  // היא פתוחה, נתיב התהליך שלה אומר בדיוק איפה היא.
  group('detectRunningInstall', () {
    test('null כשאוצריא אינה רצה', () async {
      expect(await managerFor().detectRunningInstall(), isNull);
    });

    test(
      'גוזר תיקיית התקנה מנתיב התהליך, וקורא ממנו גרסה',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final dir = Directory(p.join(dataDir.path, 'מיקום מוזר'))
          ..createSync(recursive: true);
        final exe = p.join(dir.path, 'otzaria.exe');
        await File(_systemExe).copy(exe);

        final detected =
            await managerFor(runningOtzariaPath: exe).detectRunningInstall();

        expect(detected, isNotNull);
        expect(detected!.installDir, dir.path);
        expect(detected.launchPath, exe);
        expect(detected.installedTagName, isNotEmpty);
      },
      testOn: 'windows',
    );

    test(
      'נתיב תהליך שאין ממנו גרסה אינו נחשב התקנה',
      () async {
        final exe = p.join(dataDir.path, 'otzaria.exe');
        File(exe).writeAsStringSync('לא exe');

        expect(
          await managerFor(runningOtzariaPath: exe).detectRunningInstall(),
          isNull,
        );
      },
      testOn: 'windows',
    );

    test(
      'התהליך הרץ קודם לתיקיות ברירת המחדל — גם כשיש התקנה מוכרת',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final managed = Directory(p.join(dataDir.path, 'otzaria-app'))
          ..createSync(recursive: true);
        await File(_systemExe).copy(p.join(managed.path, 'otzaria.exe'));

        final running = Directory(p.join(dataDir.path, 'D-Otzaria'))
          ..createSync(recursive: true);
        final runningExe = p.join(running.path, 'otzaria.exe');
        await File(_systemExe).copy(runningExe);

        final check =
            await managerFor(runningOtzariaPath: runningExe).checkForUpdate();

        expect(check.currentState!.launchPath, runningExe);
      },
      testOn: 'windows',
    );

    // הזיהוי חייב לשרוד את סגירת אוצריא — שזה בדיוק מה שמבקשים מהמשתמש
    // לעשות מיד אחרי שהוא רואה את ההודעה "אוצריא פתוחה".
    test(
      'מה שזוהה מהתהליך נשמר, ונשאר גם אחרי שאוצריא נסגרה',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final dir = Directory(p.join(dataDir.path, 'התקנה שלי'))
          ..createSync(recursive: true);
        final exe = p.join(dir.path, 'otzaria.exe');
        await File(_systemExe).copy(exe);

        await managerFor(runningOtzariaPath: exe).checkForUpdate();
        // מנהל חדש, ואוצריא כבר אינה רצה.
        final afterClose = await managerFor().checkForUpdate();

        expect(afterClose.currentState!.launchPath, exe);
      },
      testOn: 'windows',
    );
  });

  group('running Otzaria from a read-only location on macOS', () {
    Future<String> bundleIn(String dir) async {
      final contents = Directory(p.join(dir, 'Otzaria.app', 'Contents'));
      await contents.create(recursive: true);
      await File(p.join(contents.path, 'Info.plist')).writeAsString(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<plist version="1.0"><dict>'
        '<key>CFBundleShortVersionString</key><string>0.9.97</string>'
        '</dict></plist>\n',
      );
      return p.dirname(contents.path);
    }

    Future<void> setWritable(String dir, {required bool writable}) async {
      await Process.run('chmod', [writable ? '755' : '555', dir]);
    }

    test(
      'a mounted image is neither adopted nor persisted',
      () async {
        final volume = p.join(dataDir.path, 'Volumes', 'Otzaria');
        final bundle = await bundleIn(volume);
        await setWritable(volume, writable: false);
        addTearDown(() => setWritable(volume, writable: true));

        final environment = {'HOME': p.join(dataDir.path, 'home')};
        final whileRunning = await managerFor(
          platform: OtzariaTargetPlatform.macos,
          environment: environment,
          runningOtzariaPath: bundle,
        ).checkForUpdate();
        final afterClose = await managerFor(
          platform: OtzariaTargetPlatform.macos,
          environment: environment,
        ).checkForUpdate();

        expect(whileRunning.currentState?.installDir, isNot(volume));
        expect(afterClose.currentState?.installDir, isNot(volume));
      },
      testOn: 'mac-os',
    );

    test(
      'a writable location is still adopted and persisted',
      () async {
        final folder = p.join(dataDir.path, 'My Apps');
        final bundle = await bundleIn(folder);

        final environment = {'HOME': p.join(dataDir.path, 'home')};
        await managerFor(
          platform: OtzariaTargetPlatform.macos,
          environment: environment,
          runningOtzariaPath: bundle,
        ).checkForUpdate();
        final afterClose = await managerFor(
          platform: OtzariaTargetPlatform.macos,
          environment: environment,
        ).checkForUpdate();

        expect(afterClose.currentState?.launchPath, bundle);
      },
      testOn: 'mac-os',
    );

    test(
      'an App Translocation copy is neither adopted nor persisted',
      () async {
        final translocated = p.join(
          dataDir.path,
          'private',
          'var',
          'folders',
          'AppTranslocation',
          'ABCD-1234',
          'd',
        );
        final bundle = await bundleIn(translocated);

        final environment = {'HOME': p.join(dataDir.path, 'home')};
        final whileRunning = await managerFor(
          platform: OtzariaTargetPlatform.macos,
          environment: environment,
          runningOtzariaPath: bundle,
        ).checkForUpdate();
        final afterClose = await managerFor(
          platform: OtzariaTargetPlatform.macos,
          environment: environment,
        ).checkForUpdate();

        expect(whileRunning.currentState?.installDir, isNot(translocated));
        expect(afterClose.currentState?.installDir, isNot(translocated));
      },
      testOn: 'mac-os',
    );

    test(
      'a read-only folder outside /Volumes and the known dirs is still adopted',
      () async {
        final folder = p.join(dataDir.path, 'opt', 'apps');
        final bundle = await bundleIn(folder);
        await setWritable(folder, writable: false);
        addTearDown(() => setWritable(folder, writable: true));

        final environment = {'HOME': p.join(dataDir.path, 'home')};
        final whileRunning = await managerFor(
          platform: OtzariaTargetPlatform.macos,
          environment: environment,
          runningOtzariaPath: bundle,
        ).checkForUpdate();
        final afterClose = await managerFor(
          platform: OtzariaTargetPlatform.macos,
          environment: environment,
        ).checkForUpdate();

        expect(whileRunning.currentState?.launchPath, bundle);
        expect(afterClose.currentState?.launchPath, bundle);
      },
      testOn: 'mac-os',
    );
  });

  // סדר החיפוש מ-AGENTS.md §5: התיקייה המנוהלת קודם, ואחריה מיקומי
  // ברירת המחדל האמיתיים של ה-installer של אוצריא.
  group('זיהוי אוטומטי — סדר תיקיות ברירת המחדל בווינדוס', () {
    late String localAppData;
    late String programFiles;
    late String legacyDir;

    Future<void> installFakeOtzaria(String dir) async {
      await Directory(dir).create(recursive: true);
      await File(_systemExe).copy(p.join(dir, 'otzaria.exe'));
    }

    setUp(() async {
      localAppData = p.join(dataDir.path, 'env', 'LocalAppData');
      programFiles = p.join(dataDir.path, 'env', 'ProgramFiles');
      legacyDir = p.join(dataDir.path, 'env', 'legacy', 'אוצריא');
    });

    test(
      'התיקייה המנוהלת מנצחת, ואחריה LocalAppData, ProgramFiles\\Otzaria '
      'ו-ProgramFiles\\אוצריא, ובסוף התיקייה הישנה',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }

        // מסודר לפי העדיפות הצפויה; בכל סבב מוחקים את הזוכה הקודם ובודקים
        // מי תופס את מקומו.
        final byPriority = [
          p.join(dataDir.path, 'otzaria-app'),
          p.join(localAppData, 'Programs', 'Otzaria'),
          p.join(programFiles, 'Otzaria'),
          p.join(programFiles, 'אוצריא'),
          legacyDir,
        ];
        for (final dir in byPriority) {
          await installFakeOtzaria(dir);
        }

        final manager = managerFor(
          environment: {
            'LOCALAPPDATA': localAppData,
            'ProgramFiles': programFiles,
          },
          legacyInstallDirs: [legacyDir],
        );

        for (final expected in byPriority) {
          final check = await manager.checkForUpdate();
          expect(check.currentState, isNotNull, reason: expected);
          expect(check.currentState!.installDir, expected);
          await Directory(expected).delete(recursive: true);
        }

        expect((await manager.checkForUpdate()).currentState, isNull);
      },
      testOn: 'windows',
    );

    test(
      'משתני סביבה חסרים/ריקים אינם מייצרים נתיבים שבורים',
      () async {
        final manager = managerFor(
            environment: const {'LOCALAPPDATA': '', 'ProgramFiles': ''});

        await expectLater(manager.checkForUpdate(), completes);
      },
      testOn: 'windows',
    );

    test(
      'תיקייה מהרג׳יסטרי מזוהה — גם כשאינה באף מיקום ברירת מחדל',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final registered = p.join(dataDir.path, 'תיקייה שלי', 'אוצריא');
        await installFakeOtzaria(registered);

        final check = await managerFor(registeredInstallDirs: [registered])
            .checkForUpdate();

        expect(check.currentState!.installDir, registered);
      },
      testOn: 'windows',
    );

    // ה-DisplayName ברג׳יסטרי נבחר בהכלה, ולכן "HebrewBooks לאוצריא" —
    // מוצר אחר — נכנס לרשימה, והלאנצ׳ר קרא גרסה (2.12.0) מה-exe הזר שלו,
    // הכריז installedIsNewer וסירב להתקין אוצריא בכלל.
    test(
      'תיקייה מהרג׳יסטרי בלי exe של אוצריא אינה נחשבת התקנה',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final registered = p.join(dataDir.path, 'Otzaria HebrewBooks Search');
        await Directory(registered).create(recursive: true);
        await File(_systemExe)
            .copy(p.join(registered, 'HebrewBooksSearchService.exe'));

        final check = await managerFor(
          registeredInstallDirs: [registered],
          environment: {
            'LOCALAPPDATA': localAppData,
            'ProgramFiles': programFiles,
          },
        ).checkForUpdate();

        expect(check.currentState?.installDir, isNot(registered));
        expect(check.currentState, isNull);
      },
      testOn: 'windows',
    );

    // הצד השני של אותו כלל: בתיקייה ייעודית שהשם שבתוכה השתנה, ה-fallback
    // עדיין תופס — אחרת שינוי שם ה-exe באוצריא היה מנתק את הזיהוי. אפליקציית
    // Flutter נושאת איתה את `flutter_windows.dll`, וזה מה שמזהה אותה.
    test(
      'תיקיית ברירת מחדל עם exe בשם אחר של אפליקציית Flutter עדיין מזוהה',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final defaultDir = p.join(localAppData, 'Programs', 'Otzaria');
        await Directory(defaultDir).create(recursive: true);
        await File(_systemExe).copy(p.join(defaultDir, 'sefaria-reader.exe'));
        await File(p.join(defaultDir, 'flutter_windows.dll')).writeAsString('');

        final check = await managerFor(
          environment: {'LOCALAPPDATA': localAppData},
        ).checkForUpdate();

        expect(check.currentState!.installDir, defaultDir);
      },
      testOn: 'windows',
    );

    test(
      'exe זר בשורש התיקייה, או DLL של Flutter בתיקייה אחרת, אינם התקנה; '
      'ואפליקציית Flutter אמיתית מנצחת exe זר',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final defaultDir = p.join(localAppData, 'Programs', 'Otzaria');
        final environment = {'LOCALAPPDATA': localAppData};
        await Directory(p.join(defaultDir, 'tools')).create(recursive: true);
        await File(_systemExe).copy(p.join(defaultDir, 'tool.exe'));
        await File(p.join(defaultDir, 'tools', 'flutter_windows.dll'))
            .writeAsString('');

        expect(
          (await managerFor(environment: environment).checkForUpdate())
              .currentState,
          isNull,
        );

        final app = p.join(defaultDir, 'app');
        await Directory(app).create();
        await File(_systemExe).copy(p.join(app, 'renamed.exe'));
        await File(p.join(app, 'flutter_windows.dll')).writeAsString('');

        final check =
            await managerFor(environment: environment).checkForUpdate();
        expect(check.currentState!.launchPath, p.join(app, 'renamed.exe'));
      },
      testOn: 'windows',
    );

    // #446: אחרי הסרת אוצריא נשארים בתיקייה קבצי משתמש (תוספים וכדומה), ו-exe
    // זר מהם נקרא כגרסת אוצריא המותקנת ("1.0.0") במקום "לא מותקנת".
    for (final scenario in [
      (
        name: 'תיקיית ברירת מחדל',
        root: (String data, String local) =>
            p.join(local, 'Programs', 'Otzaria'),
      ),
      (
        name: 'התיקייה המנוהלת',
        root: (String data, String local) => p.join(data, 'otzaria-app'),
      ),
    ]) {
      test(
        'exe זר שנשאר אחרי הסרת אוצריא אינו נחשב התקנה — ${scenario.name}',
        () async {
          if (!File(_systemExe).existsSync()) {
            markTestSkipped('אין $_systemExe במכונה הזאת');
            return;
          }
          final dir = scenario.root(dataDir.path, localAppData);
          final leftover = p.join(dir, 'plugins', 'ocr-library');
          await Directory(leftover).create(recursive: true);
          await File(_systemExe).copy(p.join(leftover, 'ocr-helper.exe'));

          final check = await managerFor(
            environment: {'LOCALAPPDATA': localAppData},
          ).checkForUpdate();

          expect(check.currentState, isNull);
        },
        testOn: 'windows',
      );
    }

    test(
      'הרג׳יסטרי קודם למיקומי ברירת המחדל, והתיקייה המנוהלת קודמת לשניהם',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final managed = p.join(dataDir.path, 'otzaria-app');
        final registered = p.join(dataDir.path, 'רשום-ברג׳יסטרי');
        final fromEnv = p.join(localAppData, 'Programs', 'Otzaria');
        for (final dir in [managed, registered, fromEnv]) {
          await installFakeOtzaria(dir);
        }

        final manager = managerFor(
          environment: {'LOCALAPPDATA': localAppData},
          registeredInstallDirs: [registered],
        );

        for (final expected in [managed, registered, fromEnv]) {
          final check = await manager.checkForUpdate();
          expect(check.currentState!.installDir, expected, reason: expected);
          await Directory(expected).delete(recursive: true);
        }
      },
      testOn: 'windows',
    );

    test(
      'כשההתקנה כבר ידועה אין סריקת רג׳יסטרי בכלל — היא עולה ~200ms',
      () async {
        if (!File(_systemExe).existsSync()) {
          markTestSkipped('אין $_systemExe במכונה הזאת');
          return;
        }
        final known = p.join(dataDir.path, 'ידועה');
        await installFakeOtzaria(known);
        final registry = _FakeInstallRegistry(const []);
        final manager = OtzariaManager(
          dataDir: dataDir.path,
          platform: OtzariaTargetPlatform.windows,
          environment: const {},
          runningLocator: _FakeRunningLocator(null),
          installRegistry: registry,
        );
        addTearDown(manager.dispose);

        final detected = await manager.detectExistingInstall(customDir: known);
        await manager.adoptExistingInstall(detected!);
        registry.calls = 0;

        await manager.checkForUpdate();

        expect(registry.calls, 0);
      },
      testOn: 'windows',
    );
  });

  // הלנדמיין: אין נפילה חזרה ל-GitHub במסלול הבדיקה. אין דרך להזריק
  // ללקוח ה-HTTP של המנהל, ולכן נאכף גם על גוף המתודה עצמו.
  test('checkForUpdate קוראת רק מהמראה — בלי לקוח הרשת', () {
    final source =
        File(p.join('lib', 'src', 'otzaria_manager.dart')).readAsStringSync();
    final body = source.substring(
      source.indexOf('Future<OtzariaUpdateCheckResult> checkForUpdate()'),
      source.indexOf('Future<OtzariaInstallState> update('),
    );

    expect(body, contains('_mirror.load()'));
    expect(body, isNot(contains('_releaseClient')));
    expect(body, isNot(contains('fetchLatestRelease')));
  });

  // ב-macOS ההתקנה מחליפה את חבילת ה-`.app` כולה ומוחקת את הקודמת;
  // `unlink` שם מצליח על קבצים פתוחים, ולכן אוצריא שרצה הייתה נשארת בלי
  // הקבצים שלה. בווינדוס המתקין של Inno הוא שמכריע, ולכן אין שם סירוב.
  group('macOS: לא מתקינים על אוצריא פתוחה', () {
    OtzariaRelease macRelease(String tag) => OtzariaRelease(
          tagName: tag,
          name: 'Otzaria $tag',
          isPrerelease: false,
          isDraft: false,
          publishedAt: DateTime.utc(2026, 1, 1),
          installerKind: OtzariaInstallerKind.macAppZip,
          installerAssetName: 'otzaria-macos.zip',
          installerDownloadUrl: 'https://example.invalid/$tag',
          installerSizeBytes: _installerBytes.length,
        );

    test('update מסרב בהודעה, ולא נוגע בכלום', () async {
      await writeMirror(stable: macRelease('0.9.96'));
      final manager = managerFor(
        platform: OtzariaTargetPlatform.macos,
        runningOtzariaPath: '/Applications/אוצריא.app',
        environment: {'HOME': p.join(dataDir.path, 'home')},
      );

      await expectLater(
        manager.update(await manager.checkForUpdate()),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          AppL10n.strings.appDomain.macCloseOtzariaBeforeInstall,
        )),
      );
    });

    test('בווינדוס אותה מראה אינה נחסמת על תהליך רץ', () async {
      // אותו תרחיש בדיוק, פלטפורמה אחרת: הסירוב לא זלג לשם. ההתקנה תיכשל
      // בהמשך (אין מתקין אמיתי), אבל **לא** בהודעה של macOS.
      await writeMirror(stable: _release('0.9.96', isPrerelease: false));
      final manager = managerFor(runningOtzariaPath: _systemExe);
      final check = await manager.checkForUpdate();

      Object? thrown;
      try {
        await manager.update(check);
      } catch (e) {
        thrown = e;
      }

      expect(
        '$thrown',
        isNot(contains(AppL10n.strings.appDomain.macCloseOtzariaBeforeInstall)),
      );
    });
  });

  // Seen on a removable drive: every write of the state file was denied.
  group('state file that cannot be written', () {
    late String unwritableStateDir;

    setUp(() async {
      // A directory cannot be created under a regular file, on any platform.
      final blocker = File(p.join(dataDir.path, 'blocker'));
      await blocker.writeAsString('x');
      unwritableStateDir = p.join(blocker.path, 'state');
    });

    test(
        'update: the install that succeeded is reported, and the failure '
        'is logged', () async {
      final portableDir = p.join(dataDir.path, 'OtzariaPortable');
      await Directory(portableDir).create(recursive: true);
      final exe = p.join(portableDir, 'otzaria.exe');
      await File(exe).writeAsString('exe');
      await File(p.join(portableDir, OtzariaInstaller.portableMarkerFileName))
          .writeAsString('');
      const assetName = 'setup.bat';
      final script = Platform.isWindows
          ? '@echo off\r\nexit /b 0\r\n'
          : '#!/bin/sh\nexit 0\n';
      final release = OtzariaRelease(
        tagName: '0.9.96',
        name: 'Otzaria 0.9.96',
        isPrerelease: false,
        isDraft: false,
        publishedAt: DateTime.utc(2026, 1, 1),
        installerKind: OtzariaInstallerKind.windowsSetupExe,
        installerAssetName: assetName,
        installerDownloadUrl: 'https://example.invalid/0.9.96',
        installerSizeBytes: utf8.encode(script).length,
      );
      await writeMirror(stable: release);
      final installerPath =
          p.join(mirrorDir(), 'installers', '0.9.96', assetName);
      await File(installerPath).writeAsString(script);
      if (!Platform.isWindows) {
        await Process.run('chmod', ['+x', installerPath]);
      }
      final failures = <FileSystemException>[];

      final state = await managerFor(
        stateDir: unwritableStateDir,
        onStateNotSaved: failures.add,
      ).update(
        OtzariaUpdateCheckResult(
          currentState: OtzariaInstallState(
            installedTagName: '0.9.90',
            installDir: portableDir,
            launchPath: exe,
          ),
        ),
        useWizard: true,
      );

      expect(state.launchPath, exe);
      expect(failures, hasLength(1));
    });

    test(
        'checkForUpdate: the running install is still detected, and the '
        'failure is logged', () async {
      if (!File(_systemExe).existsSync()) {
        markTestSkipped('אין $_systemExe במכונה הזאת');
        return;
      }
      final failures = <FileSystemException>[];

      final check = await managerFor(
        runningOtzariaPath: _systemExe,
        stateDir: unwritableStateDir,
        onStateNotSaved: failures.add,
      ).checkForUpdate();

      expect(check.currentState?.launchPath, _systemExe);
      expect(failures, hasLength(1));
    }, testOn: 'windows');

    test(
        'adoptExistingInstall still fails: a picked folder is not '
        're-detectable', () async {
      final manager = managerFor(stateDir: unwritableStateDir);

      await expectLater(
        manager.adoptExistingInstall(OtzariaInstallState(
          installedTagName: '0.9.96',
          installDir: dataDir.path,
          launchPath: p.join(dataDir.path, 'otzaria.exe'),
        )),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  test(
    'a click on a portable install updates it silently with /PORTABLE',
    () async {
      final portableDir = p.join(dataDir.path, 'OtzariaPortable');
      await Directory(portableDir).create(recursive: true);
      final exe = p.join(portableDir, 'otzaria.exe');
      await File(exe).writeAsString('exe');
      await File(p.join(portableDir, OtzariaInstaller.portableMarkerFileName))
          .writeAsString('');
      final argsFile = p.join(dataDir.path, 'args.txt');
      final script =
          '#!/bin/sh\nfor a in "\$@"; do echo "\$a"; done > "$argsFile"\n';
      final release = OtzariaRelease(
        tagName: '0.9.96',
        name: 'Otzaria 0.9.96',
        isPrerelease: false,
        isDraft: false,
        publishedAt: DateTime.utc(2026, 1, 1),
        installerKind: OtzariaInstallerKind.windowsSetupExe,
        installerAssetName: 'otzaria-0.9.96-windows.exe',
        installerDownloadUrl: 'https://example.invalid/0.9.96',
        installerSizeBytes: utf8.encode(script).length,
      );
      await writeMirror(stable: release);
      final installerPath = p.join(
          mirrorDir(), 'installers', '0.9.96', 'otzaria-0.9.96-windows.exe');
      await File(installerPath).writeAsString(script);
      await Process.run('chmod', ['+x', installerPath]);

      final state = await managerFor().update(
        OtzariaUpdateCheckResult(
          currentState: OtzariaInstallState(
            installedTagName: '0.9.90',
            installDir: portableDir,
            launchPath: exe,
          ),
        ),
        useWizard: true,
      );

      final args = File(argsFile).readAsLinesSync();
      expect(
          args, containsAll(['/VERYSILENT', '/DIR=$portableDir', '/PORTABLE']));
      expect(state.installDir, portableDir);
    },
    testOn: '!windows',
  );

  // לנדמיין שני: להתקנה חדשה בווינדוס אין תיקיית יעד משלנו. אין דרך
  // להזריק לתהליך שהמתקין מריץ, ולכן גם זה נאכף על הקוד עצמו.
  test('התקנה חדשה בווינדוס אינה כופה תיקייה — רק macOS צריך אחת', () {
    final source =
        File(p.join('lib', 'src', 'otzaria_manager.dart')).readAsStringSync();
    final body = source.substring(
      source.indexOf('Future<String?> _installDirFor('),
      source.indexOf('Future<void> launch({'),
    );

    expect(body, contains('OtzariaTargetPlatform.macos'));
    expect(body, contains('resolveDefaultInstallDir()'));
    // ווינדוס נופל ל-null, כלומר "בלי /DIR=".
    expect(body, contains(': null'));

    // ומי שמתקין לא קורא לברירת המחדל בעצמו, כי אז הניחוש היה חוזר. בלי
    // שורות ה-doc — הן מסבירות את ההחלטה, וגם מזכירות את שם המתודה.
    final updateBody = source
        .substring(
          source.indexOf('Future<OtzariaInstallState> update('),
          source.indexOf('Future<String?> _installDirFor('),
        )
        .split('\n')
        .where((line) => !line.trimLeft().startsWith('///'))
        .join('\n');
    expect(updateBody, contains('_installDirFor('));
    expect(updateBody, isNot(contains('resolveDefaultInstallDir')));
  });

  // מסלול האשף לא משתיק ולא מסמן משימות במקום המשתמש. `/DIR=` כן נמסר —
  // אבל רק מהתיקייה שנמסרה לו, כדי שעדכון ייכנס למקום ההתקנה הקיימת.
  // גם כאן אין דרך להזריק לתהליך, ולכן זה נאכף על הקוד.
  // החריג היחיד ל-MERGETASKS הוא `cleanInstallWizardArgs` (איפוס, בהתקנה נקייה).
  test('מסלול האשף אינו משתיק, ומוסר /DIR= רק מהתיקייה שנמסרה', () {
    final source = File(
      p.join('lib', 'src', 'services', 'otzaria_installer.dart'),
    ).readAsStringSync();
    final body = source.substring(
      source.indexOf('Future<OtzariaInstallState> installWithWizard('),
      source.indexOf('static const Duration wizardDetectTimeout'),
    );

    expect(body, contains('/LOG='));
    expect(body, contains("if (installDir != null) '/DIR=\$installDir'"));
    expect(body, isNot(contains('MERGETASKS')));
    expect(body, isNot(contains('VERYSILENT')));
    expect(body, isNot(contains('SUPPRESSMSGBOXES')));
  });
}

/// "אוצריא רצה מהנתיב הזה" קבוע — במקום לשאול את המערכת מה פתוח כרגע.
/// כמו `MacAppVersionReader.readVersion`, בלי `plutil` — כדי שהבדיקה תרוץ בכל
/// מחשב.
class _PlistVersionReader implements InstalledVersionReader {
  const _PlistVersionReader();

  @override
  String? readVersion(String launchPath) {
    final plist =
        File(p.join(launchPath, 'Contents', 'Info.plist')).readAsStringSync();
    String? key(String name) =>
        RegExp('<key>$name</key>\\s*<string>([^<]*)</string>')
            .firstMatch(plist)
            ?.group(1);
    final version = key('CFBundleShortVersionString');
    final build = key('CFBundleVersion');
    return version == null || build == null ? version : '$version+$build';
  }
}

class _FakeRunningLocator extends RunningOtzariaLocator {
  const _FakeRunningLocator(this.launchPath);

  final String? launchPath;

  @override
  Future<RunningOtzariaProbe> probe() async =>
      (isRunning: launchPath != null, launchPath: launchPath);
}

/// קולט את נתיב ההפעלה (ואת קישור העומק, אם נמסר) במקום להריץ תהליך אמיתי.
class _RecordingLauncher extends OtzariaLauncher {
  final List<String> launched = [];
  final List<String?> uris = [];

  @override
  Future<void> launch(String launchPath, {String? withUri}) async {
    launched.add(launchPath);
    uris.add(withUri);
  }
}

/// מנטרל את הרג'יסטרי האמיתי: בלעדיו הבדיקות במכונת פיתוח עם אוצריא
/// מותקנת היו מזהות דווקא אותה.
class _FakeInstallRegistry extends WindowsInstallRegistry {
  _FakeInstallRegistry([this.dirs = const []]);

  final List<String> dirs;

  /// כמה פעמים נסרק הרג'יסטרי — הסריקה יקרה, ויש מסלול שאמור לדלג עליה.
  int calls = 0;

  @override
  Future<List<String>> otzariaInstallDirs() async {
    calls++;
    return dirs;
  }
}
