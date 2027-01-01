import 'package:custom_apps_manager/custom_apps_manager.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  /// רישום הסרה מזויף. הצילום האמיתי נבדק מול הרג'יסטרי עצמו ב-
  /// `otzaria_manager/test/windows_install_registry_test.dart`; כאן נבדקת
  /// ההחלטה — מה נלמד ממה שהופיע.
  UninstallEntry entry(
    String keyName,
    String displayName, {
    String? installDir,
  }) =>
      UninstallEntry(
        keyName: keyName,
        displayName: displayName,
        installDir: installDir,
      );

  /// שינה מדומה: הלולאה עדיין מתקדמת בזמן הווירטואלי שלה ולכן מסתיימת,
  /// אבל הבדיקה אינה מחכה דקה אמיתית.
  Future<void> noSleep(Duration _) async {}

  InstallLearner learnerWith({
    List<List<UninstallEntry>> rounds = const [],
    String? exe,
    void Function()? onStart,
    Future<void> Function(Duration)? sleep,
  }) {
    var call = 0;
    return InstallLearner(
      onStart: onStart,
      sleep: sleep ?? noSleep,
      lookupUninstallEntries: () async {
        final index = call < rounds.length ? call : rounds.length - 1;
        call++;
        return rounds.isEmpty ? const [] : rounds[index];
      },
      lookupExe: exe == null ? null : (dir, _) async => p.join(dir, exe),
    );
  }

  group('הצילום שלפני ההתקנה', () {
    test('בלי תפר — רשימה ריקה, ולא שגיאה', () async {
      expect(await const InstallLearner().snapshot(), isEmpty);
    });

    test('תפר שזורק אינו מפיל את ההתקנה', () async {
      final learner = InstallLearner(
        lookupUninstallEntries: () async => throw StateError('אין הרשאה'),
      );
      expect(await learner.snapshot(), isEmpty);
    });
  });

  group('מה נלמד מהרישום שהופיע', () {
    test('רישום חדש בודד — נלמדים גם התבנית וגם שם קובץ ההרצה', () async {
      final dir = p.join(tempMirrorRoot(), 'Program Files', 'MyApp');
      writeFile(p.join(dir, 'myapp.exe'));

      final learned = await learnerWith(
        rounds: [
          [entry('{OLD}_is1', 'Something Else 1.0')],
          [
            entry('{OLD}_is1', 'Something Else 1.0'),
            entry('{NEW}_is1', 'MyApp 1.4.2', installDir: dir),
          ],
        ],
        exe: 'myapp.exe',
      ).learn(
        descriptor: descriptor(name: 'MyApp'),
        before: [entry('{OLD}_is1', 'Something Else 1.0')],
        installerFileName: 'MyApp-Setup-1.4.2.exe',
      );

      final rules = learned.rules;
      expect(rules, isNotNull);
      expect(rules!.exeName, 'myapp.exe');
      // התיקייה שהתגלתה חוזרת, ולא נזרקת — היא מה שנרשם ל-locations.json.
      expect(learned.installDir, dir);
      // התבנית ולא ה-`DisplayName` הגולמי — היא צריכה לשרוד את הגרסה הבאה.
      expect(
        RegistryDisplayNamePattern.matches(
            rules.registryDisplayName!, 'MyApp 9.9.9'),
        isTrue,
      );
    });

    test('רגרסיה #203: כללים שנלמדו בטעות מתוכנה אחרת נלמדים מחדש', () async {
      final ocrDir = p.join(tempMirrorRoot(), 'Windows OCR');
      final zayitDir = p.join(tempMirrorRoot(), 'Zayit');
      writeFile(p.join(zayitDir, 'Zayit.exe'));
      final before = [
        entry('ocr', 'Windows 11 OCR', installDir: ocrDir),
        entry('zayit', 'Zayit 0.6.13', installDir: zayitDir),
      ];
      final now = [
        before.first,
        entry('zayit', 'Zayit 0.6.14', installDir: zayitDir)
      ];

      final learned = await learnerWith(rounds: [now], exe: 'Zayit.exe').learn(
        descriptor: descriptor(
          name: 'Zayit',
          detect: AppDetectRules(
            exeName: 'ocr.exe',
            registryDisplayName:
                RegistryDisplayNamePattern.fromDisplayName('Windows 11 OCR'),
          ),
        ),
        before: before,
        installerFileName: 'Zayit-0.6.14-windows-x64.exe',
      );

      expect(learned.rules?.exeName, 'Zayit.exe');
      expect(
        RegistryDisplayNamePattern.matches(
            learned.rules!.registryDisplayName!, 'Zayit'),
        isTrue,
      );
      expect(learned.installDir, zayitDir);
    });

    test('שם עברי ו-DisplayName אנגלי תקין אינם נדרסים ואינם ממתינים',
        () async {
      final before = [entry('{Z}', 'Zayit', installDir: r'C:\Z')];
      final now = [
        ...before,
        entry('{VC}', 'Microsoft Visual C++ 2015', installDir: r'C:\VC'),
      ];
      var started = 0;

      final learned =
          await learnerWith(rounds: [now], onStart: () => started++).learn(
        descriptor: descriptor(
          name: 'זית',
          detect: AppDetectRules(
            exeName: 'Zayit.exe',
            registryDisplayName:
                RegistryDisplayNamePattern.fromDisplayName('Zayit'),
          ),
        ),
        before: before,
        installerFileName: 'Setup.exe',
      );

      expect(learned.rules, isNull);
      expect(started, 0);
    });

    test('רישום ישן ולא קשור שמזכיר את השם אינו דורס כללים תקינים', () async {
      final before = [
        entry('{J}', 'Oracle JDK 21', installDir: r'C:J'),
        entry('{U}', 'Java Auto Updater', installDir: r'C:U'),
      ];
      var started = 0;

      final learned = await learnerWith(
        rounds: [before],
        exe: 'jusched.exe',
        onStart: () => started++,
      ).learn(
        descriptor: descriptor(
          name: 'Java',
          detect: AppDetectRules(
            exeName: 'java.exe',
            registryDisplayName:
                RegistryDisplayNamePattern.fromDisplayName('Oracle JDK 21'),
          ),
        ),
        before: before,
      );

      expect(learned.rules, isNull);
      expect(started, 0);
    });

    for (final helperWasInstalled in [false, true]) {
      test(
          'כלל תקין שהרישום שלו השתנה נשמר לצד מעדכן Java: $helperWasInstalled',
          () async {
        final before = [
          entry('jdk', 'Oracle JDK 21', installDir: r'C:\JDK'),
          if (helperWasInstalled)
            entry('updater', 'Java Auto Updater 1.0',
                installDir: r'C:\Updater'),
        ];
        final now = [
          entry('jdk', 'Oracle JDK 22', installDir: r'C:\JDK'),
          entry('updater', 'Java Auto Updater 2.0', installDir: r'C:\Updater'),
        ];

        final learned =
            await learnerWith(rounds: [now], exe: 'jusched.exe').learn(
          descriptor: descriptor(
            name: 'Java',
            detect: AppDetectRules(
              exeName: 'java.exe',
              registryDisplayName:
                  RegistryDisplayNamePattern.fromDisplayName('Oracle JDK 21'),
            ),
          ),
          before: before,
          installerFileName: 'Setup.exe',
        );

        expect(learned.rules, isNull);
        expect(learned.installDir, isNull);
      });
    }

    for (final helperWasInstalled in [false, true]) {
      test(
          'התקנה חוזרת בלי שינוי JDK אינה מחליפה אותו ב-Java Auto Updater: $helperWasInstalled',
          () async {
        final jdk = entry('jdk', 'Oracle JDK 21', installDir: r'C:\JDK');
        final before = [
          jdk,
          if (helperWasInstalled)
            entry('updater', 'Java Auto Updater 1.0',
                installDir: r'C:\Updater'),
        ];
        final now = [
          jdk,
          entry('updater', 'Java Auto Updater 2.0', installDir: r'C:\Updater'),
        ];

        final learned =
            await learnerWith(rounds: [now], exe: 'jusched.exe').learn(
          descriptor: descriptor(
            name: 'Java',
            detect: AppDetectRules(
              exeName: 'java.exe',
              registryDisplayName:
                  RegistryDisplayNamePattern.fromDisplayName('Oracle JDK 21'),
            ),
          ),
          before: before,
          installerFileName: 'Setup.exe',
        );

        expect(learned.rules, isNull);
        expect(learned.installDir, isNull);
      });
    }

    for (final source in [
      (name: 'Scripture Reader', repo: null, installer: 'Setup.exe'),
      (name: 'ספרייה', repo: 'Scripture-Reader', installer: 'Setup.exe'),
      (
        name: 'ספרייה',
        repo: null,
        installer: 'Scripture-Reader-2.0-windows-x64.exe'
      ),
    ]) {
      test('מילה אחת משם מלא אינה זהות שמחליפה כלל שמור: $source', () async {
        final before = [entry('calibre', 'Calibre', installDir: r'C:\Calibre')];
        final now = [
          ...before,
          entry('reader', 'Reader 2.0', installDir: r'C:\Reader')
        ];
        final learned =
            await learnerWith(rounds: [now], exe: 'reader.exe').learn(
          descriptor: AppDescriptor(
            id: 'org.example.reader',
            name: source.name,
            sourceKind: source.repo == null
                ? AppSourceKind.manual
                : AppSourceKind.github,
            github: source.repo == null
                ? null
                : GithubSource(
                    owner: 'example', repo: source.repo!, assetPattern: r'.*'),
            detect: AppDetectRules(
              exeName: 'calibre.exe',
              registryDisplayName:
                  RegistryDisplayNamePattern.fromDisplayName('Calibre'),
            ),
          ),
          before: before,
          installerFileName: source.installer,
        );
        expect(learned.rules, isNull);
        expect(learned.installDir, isNull);
      });
    }

    for (final source in [
      (
        name: 'זית',
        repo: null,
        installer: 'Zayit-0.6.14-windows-arm64-nsis.exe',
        registryName: 'Zayit'
      ),
      (
        name: 'זית',
        repo: 'Zayit',
        installer: 'Setup.exe',
        registryName: 'Zayit'
      ),
      (
        name: 'My App',
        repo: null,
        installer: 'Setup.exe',
        registryName: 'My App'
      ),
      (
        name: 'היישום שלי',
        repo: null,
        installer: 'My-App-Setup-1.4.2-windows-x64.exe',
        registryName: 'My App'
      ),
    ]) {
      test('זהות מלאה מרפאת גם עם שם עברי או שם מורכב: $source', () async {
        final before = [entry('ocr', 'Windows 11 OCR')];
        final now = [
          ...before,
          entry('app', '${source.registryName} 2.0', installDir: r'C:\App')
        ];
        final learned = await learnerWith(rounds: [now], exe: 'app.exe').learn(
          descriptor: AppDescriptor(
            id: 'org.example.app',
            name: source.name,
            sourceKind: source.repo == null
                ? AppSourceKind.manual
                : AppSourceKind.github,
            github: source.repo == null
                ? null
                : GithubSource(
                    owner: 'example', repo: source.repo!, assetPattern: r'.*'),
            detect: AppDetectRules(
              exeName: 'ocr.exe',
              registryDisplayName:
                  RegistryDisplayNamePattern.fromDisplayName('Windows 11 OCR'),
            ),
          ),
          before: before,
          installerFileName: source.installer,
        );
        expect(learned.rules?.exeName, 'app.exe');
        expect(
            RegistryDisplayNamePattern.matches(
                learned.rules!.registryDisplayName!,
                '${source.registryName} 3.0'),
            isTrue);
      });
    }

    test('רמז ארוך אינו מסתיר תוכנה אחרת שתואמת לרמז קצר באותה שכבה', () async {
      final before = [entry('ocr', 'Windows 11 OCR')];
      final now = [
        ...before,
        entry('app', 'MyApp 2.0', installDir: r'C:\App'),
        entry('other', 'OtherApp 2.0', installDir: r'C:\Other'),
      ];
      final learned = await learnerWith(rounds: [now], exe: 'other.exe').learn(
        descriptor: AppDescriptor(
          id: 'org.example.app',
          name: 'MyApp',
          sourceKind: AppSourceKind.github,
          github: const GithubSource(
              owner: 'example', repo: 'OtherApp', assetPattern: r'.*'),
          detect: AppDetectRules(
            exeName: 'ocr.exe',
            registryDisplayName:
                RegistryDisplayNamePattern.fromDisplayName('Windows 11 OCR'),
          ),
        ),
        before: before,
      );
      expect(learned.rules, isNull);
      expect(learned.installDir, isNull);
    });

    test('מפתח חדש ומפתח שהשתנה שתואמים לשם אינם ראיה יחידה', () async {
      final before = [
        entry('ocr', 'Windows 11 OCR'),
        entry('app', 'MyApp 1.0', installDir: r'C:\App'),
      ];
      final now = [
        before.first,
        entry('app', 'MyApp 2.0', installDir: r'C:\App'),
        entry('helper', 'MyApp Helper 1.0', installDir: r'C:\Helper'),
      ];

      final learned = await learnerWith(rounds: [now], exe: 'helper.exe').learn(
        descriptor: descriptor(
          name: 'MyApp',
          detect: AppDetectRules(
            exeName: 'ocr.exe',
            registryDisplayName:
                RegistryDisplayNamePattern.fromDisplayName('Windows 11 OCR'),
          ),
        ),
        before: before,
      );

      expect(learned.rules, isNull);
      expect(learned.installDir, isNull);
    });

    test('מפתח חדש ומפתח שהשתנה לאותה תוכנה נשארים ראיה יחידה', () async {
      final before = [
        entry('ocr', 'Windows 11 OCR'),
        entry('app32', 'MyApp 1.0', installDir: r'C:\App'),
      ];
      final now = [
        before.first,
        entry('app32', 'MyApp 2.0', installDir: r'C:\App'),
        entry('app64', 'MyApp 2.0', installDir: r'c:\app'),
      ];

      final learned = await learnerWith(rounds: [now], exe: 'myapp.exe').learn(
        descriptor: descriptor(
          name: 'MyApp',
          detect: AppDetectRules(
            exeName: 'ocr.exe',
            registryDisplayName:
                RegistryDisplayNamePattern.fromDisplayName('Windows 11 OCR'),
          ),
        ),
        before: before,
      );

      expect(learned.rules?.exeName, 'myapp.exe');
      expect(
        RegistryDisplayNamePattern.matches(
            learned.rules!.registryDisplayName!, 'MyApp 3.0'),
        isTrue,
      );
    });

    for (final scanFails in [false, true]) {
      test('כשל סריקת exe אינו הוכחה שאין קובץ הרצה: $scanFails', () async {
        final before = [entry('ocr', 'Windows 11 OCR')];
        final dir = p.join(tempMirrorRoot(), 'Zayit');
        if (scanFails) writeFile(p.join(dir, 'Zayit.exe'));
        var scans = 0;
        var slept = Duration.zero;
        final learner = InstallLearner(
          lookupUninstallEntries: () async {
            scans++;
            return [...before, entry('zayit', 'Zayit', installDir: dir)];
          },
          lookupExe: (_, __) async {
            if (scanFails) throw StateError('אין הרשאה');
            return null;
          },
          sleep: (duration) async => slept += duration,
        );

        final learned = await learner.learn(
          descriptor: descriptor(
            name: 'Zayit',
            detect: AppDetectRules(
              exeName: 'Zayit.exe',
              registryDisplayName:
                  RegistryDisplayNamePattern.fromDisplayName('Windows 11 OCR'),
            ),
          ),
          before: before,
        );

        if (scanFails) {
          expect(learned.rules, isNull);
          expect(learned.installDir, isNull);
        } else {
          expect(learned.rules?.exeName, isNull);
          expect(
            RegistryDisplayNamePattern.matches(
                learned.rules!.registryDisplayName!, 'Zayit'),
            isTrue,
          );
        }
        expect(scans, 1);
        expect(slept, Duration.zero);
      });
    }

    for (final failure in ['throws', 'no lookup', 'no directory']) {
      test('תיקון שנדחה בגלל סריקה חסרה יכול להצליח בהתקנה הבאה: $failure',
          () async {
        final before = [entry('ocr', 'Windows 11 OCR')];
        final now = [
          ...before,
          entry('zayit', 'Zayit 1.0',
              installDir: failure == 'no directory' ? null : r'C:\Zayit')
        ];
        final original = descriptor(
          name: 'Zayit',
          detect: AppDetectRules(
            exeName: 'OCR.exe',
            registryDisplayName:
                RegistryDisplayNamePattern.fromDisplayName('Windows 11 OCR'),
          ),
        );
        final failed = await InstallLearner(
          lookupUninstallEntries: () async => now,
          lookupExe: failure == 'no lookup'
              ? null
              : (_, __) async => throw StateError('scan failed'),
          sleep: noSleep,
        ).learn(
          descriptor: original,
          before: before,
        );
        final saved =
            original.copyWith(detect: failed.rules ?? original.detect);
        final recovered = await learnerWith(rounds: [
          [before.first, entry('zayit', 'Zayit 2.0', installDir: r'C:\Zayit')],
        ], exe: 'Zayit.exe')
            .learn(descriptor: saved, before: now);
        expect(recovered.rules?.exeName, 'Zayit.exe');
        expect(
          RegistryDisplayNamePattern.matches(
              recovered.rules!.registryDisplayName!, 'Zayit'),
          isTrue,
        );
        expect(failed.rules, isNull);
        expect(failed.installDir, isNull);
      });
    }

    test('צילום ריק לפני ההתקנה אינו הופך רישום ישן לעדות', () async {
      final old = [
        entry('{J}', 'Oracle JDK 21', installDir: r'C:\J'),
        entry('{U}', 'Java Auto Updater', installDir: r'C:\U'),
      ];

      final learned = await learnerWith(rounds: [old]).learn(
        descriptor: descriptor(
          name: 'Java',
          detect: AppDetectRules(
            exeName: 'java.exe',
            registryDisplayName:
                RegistryDisplayNamePattern.fromDisplayName('Oracle JDK 21'),
          ),
        ),
        before: const [],
      );
      expect(learned.rules, isNull);
    });

    test('תבנית קצרה משם התוכנה אינה נדרסת', () async {
      final before = [entry('{G}', 'Go Programming Language 1.22')];

      final learned = await learnerWith(rounds: [before]).learn(
        descriptor: descriptor(
          name: 'Golang',
          detect: const AppDetectRules(
            exeName: 'go.exe',
            registryDisplayName: '^Go Programming Language',
          ),
        ),
        before: before,
      );
      expect(learned.rules, isNull);
    });

    test('כללים תואמים לשם התוכנה אינם נלמדים מחדש', () async {
      final before = [entry('{A}', 'MyApp 1.0', installDir: r'C:\A')];

      final learned = await learnerWith(rounds: [before]).learn(
        descriptor: descriptor(
          name: 'MyApp',
          detect: AppDetectRules(
            exeName: 'myapp.exe',
            registryDisplayName:
                RegistryDisplayNamePattern.fromDisplayName('MyApp 1.0'),
          ),
        ),
        before: before,
      );
      expect(learned.rules, isNull);
    });

    test('רישום קיים ששמו אינו קשור לתוכנה אינו נלמד', () async {
      final before = [entry('{OTHER}_is1', 'Runtime 1.0', installDir: r'C:\R')];

      final learned = await learnerWith(rounds: [before]).learn(
        descriptor: descriptor(name: 'MyApp'),
        before: before,
      );
      expect(learned.rules, isNull);
    });

    // ⚠️ קוד יציאה 0 אינו אומר שההתקנה הסתיימה: setup.exe של Inno מחלץ עותק
    // ומשגר תהליך שני. צילום בודד מיד אחרי ההרצה היה מחמיץ את הרישום.
    test('רישום שמופיע רק בסבב מאוחר — הסקירה החוזרת תופסת אותו', () async {
      final learned = await learnerWith(
        rounds: [
          const [],
          const [],
          const [],
          [entry('{NEW}_is1', 'MyApp 1.0', installDir: r'C:\MyApp')],
        ],
      ).learn(
        descriptor: descriptor(name: 'MyApp'),
        before: const [],
      );

      expect(learned.rules, isNotNull);
      expect(learned.rules!.registryDisplayName, isNotNull);
      expect(learned.installDir, r'C:\MyApp');
    });

    test('מפתח שנולד בסבב מאוחר גובר על מפתח קיים שהתאים כבר בסבב הראשון',
        () async {
      final old = entry('{OLD}', 'MyApp Legacy', installDir: r'C:\Old');
      final learned = await learnerWith(
        rounds: [
          [old],
          [old, entry('{NEW}_is1', 'MyApp 2.0', installDir: r'C:\New')],
        ],
      ).learn(
        descriptor: descriptor(name: 'MyApp'),
        before: [old],
      );

      expect(learned.installDir, r'C:\New');
    });

    test('מפתח קיים ששמו מתאים מתקבל אחרי חלון ההמתנה, לא אחרי פסק הזמן',
        () async {
      final old = entry('{APP}', 'MyApp 1.0', installDir: r'C:\App');
      var slept = Duration.zero;
      final learned = await learnerWith(
        rounds: [
          [old],
        ],
        sleep: (d) async => slept += d,
      ).learn(
        descriptor: descriptor(name: 'MyApp'),
        before: [old],
      );

      expect(learned.installDir, r'C:\App');
      expect(slept, greaterThanOrEqualTo(InstallLearner.defaultSettle));
      expect(slept, lessThan(InstallLearner.defaultTimeout));
    });

    test('מפתח חדש יחיד שנשלל בסבב מאוחר בידי מפתח חדש שני אינו נלמד',
        () async {
      final vc = entry(
        '{VC}',
        'Microsoft Visual C++ 2015 Redistributable (x64)',
        installDir: r'C:\VC',
      );
      final app = entry('{APP}_is1', 'Zzz Tool 1.0', installDir: r'C:\Zzz');
      final learned = await learnerWith(
        rounds: [
          [vc],
          [vc, app],
        ],
      ).learn(
        descriptor: descriptor(name: 'MyApp'),
        before: const [],
      );

      expect(learned.rules, isNull);
      expect(learned.installDir, isNull);
    });

    test('כשל בסריקה לפני חלון ההמתנה אינו מאמץ את המועמד החלש', () async {
      final old = entry('{OLD}', 'MyApp Legacy', installDir: r'C:\Old');
      var call = 0;
      final learned = await InstallLearner(
        sleep: noSleep,
        lookupUninstallEntries: () async {
          if (call++ == 0) return [old];
          throw StateError('אין הרשאה');
        },
      ).learn(
        descriptor: descriptor(name: 'MyApp'),
        before: [old],
      );

      expect(learned.rules, isNull);
      expect(learned.installDir, isNull);
    });

    test('אף רישום לא הופיע — ריק, וזה מצב תקין ולא שגיאה', () async {
      final learned = await learnerWith().learn(
        descriptor: descriptor(name: 'MyApp'),
        before: const [],
      );
      expect(learned.rules, isNull);
      expect(learned.installDir, isNull);
    });
  });

  group('בחירת הרישום — שכבה 1, מפתח שנולד', () {
    // מתקין שגורר איתו VC++ Redistributable מייצר שני רישומים.
    test('רישום ששמו מזכיר את התוכנה מנצח רישום נלווה', () {
      final chosen = InstallLearner.pickEntry(
        [
          entry('{VC}', 'Microsoft Visual C++ 2015 Redistributable 14.0'),
          entry('{APP}', 'MyApp 1.4.2'),
        ],
        const [],
        InstallLearner.nameHintsFor(name: 'MyApp'),
      );
      expect(chosen!.keyName, '{APP}');
    });

    test('רמז ארוך נבדק לפני רמז קצר, ולא לפי סדר הרישומים', () {
      final chosen = InstallLearner.pickEntry(
        [
          entry('{OTHER}', 'Adobe Pro 2024'),
          entry('{APP}', 'MyApplication Pro 1.0'),
        ],
        const [],
        InstallLearner.nameHintsFor(name: 'MyApplication Pro'),
      );
      expect(chosen!.keyName, '{APP}');
    });

    test('רישום בודד מתקבל גם בלי התאמת שם — אין מועמד אחר', () {
      final chosen = InstallLearner.pickEntry(
        [entry('{APP}', 'שם שלא מזכיר כלום')],
        const [],
        InstallLearner.nameHintsFor(name: 'MyApp'),
      );
      expect(chosen!.keyName, '{APP}');
    });

    // ניחוש כאן היה מלמד את התוכנה לזהות את עצמה לפי ספרייה נלווית.
    test('כמה רישומים ואף אחד אינו מזכיר את התוכנה — מוותרים', () {
      final chosen = InstallLearner.pickEntry(
        [entry('{A}', 'Runtime A 1.0'), entry('{B}', 'Runtime B 2.0')],
        const [],
        InstallLearner.nameHintsFor(name: 'MyApp'),
      );
      expect(chosen, isNull);
    });

    test('שם קובץ ההתקנה הוא רמז בפני עצמו — גם כששם התוכנה בעברית', () {
      final chosen = InstallLearner.pickEntry(
        [entry('{VC}', 'Runtime 1.0'), entry('{APP}', 'MyApp 1.4.2')],
        const [],
        InstallLearner.nameHintsFor(
          name: 'התוכנה שלי',
          installerFileName: 'MyApp-Setup-1.4.2.exe',
        ),
      );
      expect(chosen!.keyName, '{APP}');
    });

    test('שם הריפו הוא רמז גם הוא', () {
      final hints = InstallLearner.nameHintsFor(name: 'כלי', repo: 'sefaria');
      expect(hints, contains('sefaria'));
    });

    // שם עברי חייב לשרוד את הנירמול — טווח תווים שנשמט בו סוף הבלוק היה
    // הופך כל אות עברית למפריד, והרמז היה נעלם בשקט.
    test('שם עברי מייצר רמז ומזהה רישום עברי', () {
      final chosen = InstallLearner.pickEntry(
        [entry('{A}', 'Runtime 1.0'), entry('{B}', 'אוצריא גירסה 0.9.96')],
        const [],
        InstallLearner.nameHintsFor(name: 'אוצריא'),
      );
      expect(chosen!.keyName, '{B}');
    });

    test('מספר גרסה לבדו אינו רמז', () {
      expect(InstallLearner.nameHintsFor(name: 'App 2024'), ['app']);
    });

    /// עם שכבה 3 רמז חלש מסוכן: הוא היה מאמץ תוכנה קיימת אקראית.
    test('ארכיטקטורה ומילות התקנה אינן רמזים', () {
      final hints = InstallLearner.nameHintsFor(
        name: 'MyApp',
        installerFileName: 'MyApp-Setup-1.4.2-x64.exe',
      );
      expect(hints, isNot(contains('x64')));
      expect(hints, isNot(contains('setup')));
      expect(hints, contains('myapp'));
    });

    test('סוג המתקין אינו מזהה תוכנת NSIS אחרת', () {
      final entries = [entry('nsis', 'NSIS Tool'), entry('zayit', 'זית')];
      final chosen = InstallLearner.pickEntry(
        entries,
        entries,
        InstallLearner.nameHintsFor(
          name: 'זית',
          installerFileName: 'זית-0.6.13-nsis.exe',
        ),
      );
      expect(chosen?.keyName, 'zayit');
    });

    for (final word in ['Windows', 'NSIS']) {
      for (final fromRepo in [false, true]) {
        test('$word בשם התוכנה או הריפו נשאר רמז: ריפו $fromRepo', () {
          final entries = [entry('other', 'Other'), entry('app', '$word Tool')];
          final chosen = InstallLearner.pickEntry(
            entries,
            entries,
            InstallLearner.nameHintsFor(
              name: fromRepo ? 'כלי' : word,
              repo: fromRepo ? word : null,
              installerFileName: '$word-1.0.exe',
            ),
          );
          expect(chosen?.keyName, 'app');
        });
      }
    }
  });

  /// ⚠️ המקרה שנכשל על מחשב אמיתי (`KleiKodesh`): התוכנה כבר הייתה מותקנת,
  /// וההתקנה החדשה עדכנה את **אותו מפתח**. אין מפתח חדש, ואין מה ללמוד.
  group('בחירת הרישום — התקנה חוזרת, שאינה יוצרת מפתח חדש', () {
    test('שכבה 2: מפתח שהשתנה ושמו מתאים', () {
      final before = [entry('{APP}', 'MyApp 1.0', installDir: r'C:\Old')];
      final now = [
        entry('{OTHER}', 'Something 5.0'),
        entry('{APP}', 'MyApp 1.4.2', installDir: r'C:\New'),
      ];

      final chosen = InstallLearner.pickEntry(
        now,
        before,
        InstallLearner.nameHintsFor(name: 'MyApp'),
      );
      expect(chosen!.installDir, r'C:\New');
    });

    test('שכבה 2 דורשת התאמת שם — מעדכן ברקע אינו נחשב', () {
      final before = [entry('{EDGE}', 'Microsoft Edge 130.0')];
      final now = [entry('{EDGE}', 'Microsoft Edge 131.0')];

      final chosen = InstallLearner.pickEntry(
        now,
        before,
        InstallLearner.nameHintsFor(name: 'MyApp'),
      );
      expect(chosen, isNull);
    });

    /// המקרה של כלי קודש בדיוק: שום דבר לא השתנה ברישום, כי המתקין כתב את
    /// אותם ערכים. השם הוא כל מה שנשאר.
    test('שכבה 3: מפתח קיים ששמו מתאים, גם כששום דבר לא זז', () {
      final entries = [
        entry('{OTHER}', 'Something 5.0'),
        entry('KleiKodesh', 'כלי קודש',
            installDir: r'C:\Users\x\AppData\Local\KleiKodesh'),
      ];

      final chosen = InstallLearner.pickEntry(
        entries,
        entries,
        InstallLearner.nameHintsFor(
          name: 'כלי קודש',
          repo: 'KleiKodeshProject',
          installerFileName: 'KleiKodeshSetup-v9.0.1-x64.exe',
        ),
      );
      expect(chosen!.keyName, 'KleiKodesh');
    });

    /// ה-`DisplayName` הוא לעיתים **קידומת** של הרמז ולא להפך: `KleiKodesh`
    /// מול הרמז `kleikodeshproject` שנגזר משם הריפו.
    test('ההשוואה דו-כיוונית — שם קצר מהרמז עדיין מתאים', () {
      final entries = [entry('{K}', 'KleiKodesh')];

      final chosen = InstallLearner.pickEntry(
        entries,
        entries,
        InstallLearner.nameHintsFor(name: 'x', repo: 'KleiKodeshProject'),
      );
      expect(chosen!.keyName, '{K}');
    });

    test('שם קצר אינו מתאים לרמז שרק מכיל אותו באמצע', () {
      final entries = [entry('{GIT}', 'Git', installDir: r'C:\Git')];

      final chosen = InstallLearner.pickEntry(
        entries,
        entries,
        InstallLearner.nameHintsFor(name: 'Digital Library'),
      );
      expect(chosen, isNull);
    });

    test('שם קצר שאינו מכסה יותר ממחצית הרמז אינו מתאים', () {
      final entries = [entry('{GIT}', 'Git')];

      final chosen = InstallLearner.pickEntry(
        entries,
        entries,
        InstallLearner.nameHintsFor(name: 'GitHub Desktop'),
      );
      expect(chosen, isNull);
    });

    // בשכבה 3 אין קבלה של "רישום בודד" — היא הייתה מאמצת תוכנה אקראית.
    test('שכבה 3 אינה מקבלת רישום שאינו מזכיר את התוכנה', () {
      final entries = [entry('{X}', 'תוכנה אחרת לגמרי')];

      final chosen = InstallLearner.pickEntry(
        entries,
        entries,
        InstallLearner.nameHintsFor(name: 'MyApp'),
      );
      expect(chosen, isNull);
    });

    test('מפתח שנולד מנצח מפתח קיים שגם שמו מתאים', () {
      final before = [entry('{OLD}', 'MyApp Legacy')];
      final now = [
        entry('{OLD}', 'MyApp Legacy'),
        entry('{NEW}', 'MyApp 2.0'),
      ];

      final chosen = InstallLearner.pickEntry(
        now,
        before,
        InstallLearner.nameHintsFor(name: 'MyApp'),
      );
      expect(chosen!.keyName, '{NEW}');
    });
  });

  group('רגרסיה #507: DisplayName עברי ושם ריפו לועזי', () {
    const setup = 'OtzariaResponsa-Setup-0.8.3.exe';
    final hints = InstallLearner.nameHintsFor(
      name: 'otzaria-responsa-plugin',
      repo: 'otzaria-responsa-plugin',
      installerFileName: setup,
    );

    test('עדכון של תוכנה מותקנת נלמד לפי שם המפתח', () async {
      final dir = p.join(tempMirrorRoot(), 'OtzariaResponsa');
      final now = [
        entry('Other', 'תוכנה אחרת'),
        entry('OtzariaResponsa', 'שירות בר אילן לאוצריא', installDir: dir),
      ];
      final learned = await learnerWith(
        rounds: [now],
        exe: 'responsa_helper.exe',
      ).learn(
        descriptor: descriptor(name: 'otzaria-responsa-plugin'),
        before: now,
        installerFileName: setup,
      );

      expect(learned.installDir, dir);
      expect(learned.rules?.exeName, 'responsa_helper.exe');
      expect(
        RegistryDisplayNamePattern.matches(
          learned.rules?.registryDisplayName ?? '',
          'שירות בר אילן לאוצריא',
        ),
        isTrue,
      );
    });

    test('המפתח הוא תחילית של שם הריפו', () {
      final now = [entry('KleiKodesh', 'כלי קודש'), entry('Klei', 'כלי')];
      final kleiHints = InstallLearner.nameHintsFor(
        name: 'KleiKodeshProject',
        repo: 'KleiKodeshProject',
      );
      expect(
        InstallLearner.pickEntry(now, now, kleiHints)?.keyName,
        'KleiKodesh',
      );
    });

    test('הסיומת ש-Inno מוסיף למפתח אינה מפריעה', () {
      final now = [entry('OtzariaResponsa_is1', 'שירות בר אילן')];
      expect(InstallLearner.pickEntry(now, now, hints), same(now.single));
    });

    test('מפתח של תוכנה עם שם לועזי אינו עדות', () {
      final npp = entry('Notepad++', 'Notepad++ (64-bit x64)');
      final born = entry('{G}_is1', 'עורך הטקסט');
      expect(
        InstallLearner.pickEntry([npp], [npp], ['notepadnext']),
        isNull,
      );
      expect(
        InstallLearner.pickEntry([npp, born], [npp], ['notepadnext']),
        same(born),
      );
    });

    test('רישום שנולד גובר על מפתח של רישום שלא זז', () {
      final old = entry('KleiKodesh', 'כלי קודש');
      final born = entry('{W}', 'יישומון');
      expect(
        InstallLearner.pickEntry([old, born], [old], ['kleikodeshwidget']),
        same(born),
      );
    });

    test('רישום שהשתנה מזוהה לפי המפתח גם מול שם קיים ועם זנב גרסה', () {
      final old = entry('KleiKodesh', 'כלי קודש v11.1');
      final updated = entry('KleiKodesh', 'כלי קודש v11.2');
      final unrelated = entry('{A}', 'KleiKodesh Project Tools');
      expect(
        InstallLearner.pickEntry(
          [updated, unrelated],
          [old, unrelated],
          ['kleikodesh'],
        ),
        same(updated),
      );
    });

    test('שני מפתחות תואמים שנולדו בתיקיות שונות נשארים עמומים', () {
      final now = [
        entry('KleiKodesh', 'כלי קודש', installDir: 'a'),
        entry('KleiKodesh_is1', 'כלי קודש', installDir: 'b'),
      ];
      expect(InstallLearner.pickEntry(now, [], ['kleikodesh']), isNull);
    });

    test('מפתח תואם שנולד או שהשתנה נבחר', () {
      final old = entry('KleiKodesh', 'כלי קודש');
      final updated = entry('KleiKodesh', 'כלי קודש 2');
      final other = entry('{C}', 'רכיב נלווה');
      const names = ['kleikodeshproject'];
      expect(
        InstallLearner.pickEntry([old, other], [], names),
        same(old),
      );
      expect(
        InstallLearner.pickEntry([updated, other], [old], names),
        same(updated),
      );
    });

    test('שני מפתחות תואמים בתיקיות שונות — עמום', () {
      final now = [
        entry('KleiKodesh', 'כלי קודש', installDir: 'a'),
        entry('KleiKodesh_is1', 'כלי קודש', installDir: 'b'),
      ];
      expect(
        InstallLearner.pickEntry(now, now, ['kleikodeshproject']),
        isNull,
      );
    });

    test('התאמת DisplayName קודמת להתאמת מפתח באותו רמז', () {
      final now = [entry('MyApp', 'תוכנה אחרת'), entry('{A}', 'MyApp 1.0')];
      expect(InstallLearner.pickEntry(now, now, ['myapp'])?.keyName, '{A}');
    });

    test('מפתח שרק מכיל מילה מהשם, או שהוא "Otzaria", אינו זהות', () {
      final now = [
        entry('SomePluginHost', 'מארח'),
        entry('Otzaria', 'ספרייה'),
      ];
      expect(
        InstallLearner.pickEntry(now, now, [...hints, 'otzariaforum']),
        isNull,
      );
    });
  });

  group('מה לא נדרס', () {
    test('שם קובץ הרצה שהמשתמש מילא אינו מוחלף', () async {
      final dir = p.join(tempMirrorRoot(), 'MyApp');
      writeFile(p.join(dir, 'other.exe'));

      final learned = await learnerWith(
        rounds: [
          [entry('{NEW}', 'MyApp 1.0', installDir: dir)],
        ],
        exe: 'other.exe',
      ).learn(
        descriptor: descriptor(
          name: 'MyApp',
          detect: const AppDetectRules(exeName: 'chosen-by-hand.exe'),
        ),
        before: const [],
      );

      expect(learned.rules!.exeName, 'chosen-by-hand.exe');
      expect(learned.rules!.registryDisplayName, isNotNull);
    });

    test('רשומה שכבר יודעת לזהות אינה לומדת שוב — ואינה סורקת בכלל', () async {
      var looked = false;
      final learner = InstallLearner(
        sleep: noSleep,
        lookupUninstallEntries: () async {
          looked = true;
          return const [];
        },
      );

      final learned = await learner.learn(
        descriptor: descriptor(
          name: 'MyApp',
          detect: const AppDetectRules(
            exeName: 'app.exe',
            registryDisplayName: '^MyApp',
          ),
        ),
        before: const [],
      );

      expect(learned.rules, isNull);
      expect(looked, isFalse);
    });

    test('תיקיות מוצהרות נשמרות כמות שהן', () async {
      final learned = await learnerWith(
        rounds: [
          [entry('{NEW}', 'MyApp 1.0')],
        ],
      ).learn(
        descriptor: descriptor(
          name: 'MyApp',
          detect: const AppDetectRules(dirs: [r'C:\Declared']),
        ),
        before: const [],
      );
      expect(learned.rules!.dirs, [r'C:\Declared']);
    });
  });

  group('מסלול הגיבוי — בלי רישום הסרה', () {
    test('אין רישום, אך יש תיקייה מוצהרת — שם קובץ ההרצה נלמד ממנה', () async {
      final dir = p.join(tempMirrorRoot(), 'Portable');
      writeFile(p.join(dir, 'app.exe'));

      final learned = await learnerWith(exe: 'app.exe').learn(
        descriptor: descriptor(name: 'MyApp', installDir: dir),
        before: const [],
      );

      expect(learned.rules!.exeName, 'app.exe');
      expect(learned.rules!.registryDisplayName, isNull);
    });

    test('בלי תפר סריקה ובלי רישום — אין מה ללמוד', () async {
      final learned = await const InstallLearner().learn(
        descriptor: descriptor(installDir: r'C:\Somewhere'),
        before: const [],
      );
      expect(learned.rules, isNull);
    });
  });

  test('ההודעה למשתמש נדלקת רק כשיש מה ללמוד', () async {
    var started = 0;
    await learnerWith(onStart: () => started++).learn(
      descriptor: descriptor(name: 'MyApp'),
      before: const [],
    );
    expect(started, 1);

    await learnerWith(onStart: () => started++).learn(
      descriptor: descriptor(
        name: 'MyApp',
        detect: const AppDetectRules(
          exeName: 'app.exe',
          registryDisplayName: '^MyApp',
        ),
      ),
      before: const [],
    );
    expect(started, 1);
  });

  group('"אוצריא" אינה זהות — מאגר נוסף לאוצריא', () {
    final existing = [
      entry('{VOICE}', 'שירות הדיבור של אוצריא 1.2',
          installDir: r'C:\OtzariaVoice'),
      entry('{BARILAN}', 'שירות בר אילן לאוצריא 3.0',
          installDir: r'C:\BarIlan'),
      entry('{OTZ}', 'אוצריא גירסה 0.9.98', installDir: r'C:\Otzaria'),
    ];
    final booksApp = descriptor(name: 'מאגר נוסף לאוצריא');
    const installer = 'BooksOfflineUpdate.exe';

    test('שם אקוסיסטמה בלבד אינו רמז בשכבות החלשות, גם עם קידומת', () {
      for (final noise in ['אוצריא', 'לאוצריא', 'שלאוצריא', 'Otzaria']) {
        expect(
          InstallLearner.pickEntry(
            existing,
            existing,
            InstallLearner.nameHintsFor(name: noise),
          ),
          isNull,
          reason: noise,
        );
      }
    });

    test('בלי מפתח חדש — לא נלמד כלום מרישומים של תוכנות אחרות', () async {
      final learned = await learnerWith(
        rounds: [existing],
        exe: 'otzaria-voice.exe',
      ).learn(
        descriptor: booksApp,
        before: existing,
        installerFileName: installer,
      );
      expect(learned.rules, isNull);
      expect(learned.installDir, isNull);
    });

    test('מפתח חדש עם שם התוכנה נלמד', () async {
      final now = [
        ...existing,
        entry('{BOOKS}', 'Books Offline Update - מאגר ספרים לא רשמי',
            installDir: r'C:\Books'),
      ];
      final learned = await learnerWith(
        rounds: [now],
        exe: 'BooksOfflineUpdate.exe',
      ).learn(
        descriptor: booksApp,
        before: existing,
        installerFileName: installer,
      );
      expect(learned.rules!.exeName, 'BooksOfflineUpdate.exe');
      expect(learned.installDir, r'C:\Books');
      expect(
        RegistryDisplayNamePattern.matches(
          learned.rules!.registryDisplayName!,
          'Books Offline Update - מאגר ספרים לא רשמי',
        ),
        isTrue,
      );
    });

    test('התאמה עמומה בשכבות החלשות אינה נבחרת', () {
      final before = [
        entry('{A}', 'Acme Tool 1.0', installDir: r'C:\A'),
        entry('{B}', 'Acme Tool Helper 1.0', installDir: r'C:\B'),
      ];
      final hints = InstallLearner.nameHintsFor(name: 'Acme');

      expect(InstallLearner.pickEntry(before, before, hints), isNull);

      final changed = [
        entry('{A}', 'Acme Tool 2.0', installDir: r'C:\A'),
        entry('{B}', 'Acme Tool Helper 2.0', installDir: r'C:\B'),
      ];
      expect(InstallLearner.pickEntry(changed, before, hints), isNull);
    });

    test('אותה תוכנה תחת שני מפתחות (32/64) אינה עמימות', () {
      final before = [
        entry('{A64}', 'Acme Tool 1.0', installDir: r'C:\Acme'),
        entry('{A32}', 'Acme Tool 1.0', installDir: r'c:\acme'),
        entry('{X}', 'Other 1.0'),
      ];
      final picked = InstallLearner.pickEntry(
        before,
        before,
        InstallLearner.nameHintsFor(name: 'Acme'),
      );
      expect(picked?.installDir, r'C:\Acme');
    });

    test('אותו שם בתיקיות שונות נשאר עמום', () {
      final before = [
        entry('{A}', 'Acme Tool 1.0', installDir: r'C:\A'),
        entry('{B}', 'Acme Tool 1.0', installDir: r'C:\B'),
      ];
      expect(
        InstallLearner.pickEntry(
          before,
          before,
          InstallLearner.nameHintsFor(name: 'Acme'),
        ),
        isNull,
      );
    });

    test('התאמת שם בודדת עדיין נבחרת בשכבה 3', () {
      final before = [
        entry('{A}', 'Acme Tool 1.0', installDir: r'C:\A'),
        entry('{X}', 'Other 1.0'),
      ];
      expect(
        InstallLearner.pickEntry(
          before,
          before,
          InstallLearner.nameHintsFor(name: 'Acme'),
        )!
            .keyName,
        '{A}',
      );
    });
  });
}
