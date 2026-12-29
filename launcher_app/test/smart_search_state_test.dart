// מצבי החיפוש החכם בממשק: רק `allClear` מאפשר "הכול מעודכן"; כל מצב אחר
// נאמר במפורש, בבית, באריח, בדף הספרייה ובסוף ההחלה.

import 'dart:io';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/library_module_controller.dart';
import 'package:launcher_app/src/controllers/shell_module_ports.dart';
import 'package:launcher_app/src/flows/update_here_flow.dart';
import 'package:launcher_app/src/screens/home/home_page.dart';
import 'package:launcher_app/src/screens/home/home_view_model.dart';
import 'package:launcher_app/src/screens/library_screen.dart';
import 'package:launcher_app/src/services/app_logger.dart';
import 'package:launcher_app/src/settings/app_settings.dart'
    show SemanticDownloadPreference;
import 'package:launcher_app/src/shell/home_guidance.dart';
import 'package:launcher_app/src/shell/home_guidance_session.dart';
import 'package:launcher_app/src/shell/shell_keys.dart';
import 'package:launcher_app/src/shell/shell_tasks.dart';
import 'package:library_manager/library_manager.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show LibraryUpdatePlan;

import 'test_harness.dart';
import 'test_support.dart';

/// מחזיר בדיקה מקומית שנקבעת מבחוץ, ומדמה החלה שמשנה אותה.
class _StatusManager extends LibraryManager {
  _StatusManager(String directory, this.status)
      : super(dataDir: directory, environment: const {});

  SmartSearchStatus? status;
  bool dbUpdate = false;
  Object? warning;
  void Function()? onApply;
  int applies = 0;
  bool semanticPeek = false;
  int peeks = 0;
  Object? checkError;
  Object? downloadWarning;

  @override
  Future<MirrorDownloadOutcome> downloadToMirror({
    bool includeSemanticSearch = false,
    int? readableDbSchema,
    void Function(String stage)? onStage,
    void Function(String? stage)? onCompanionStage,
    void Function(int doneAssets, int totalAssets)? onAssetProgress,
    void Function(int downloaded, int? total)? onBytesProgress,
    void Function(String assetName, Object error)? onCompanionWarning,
    void Function(String warning)? onWarning,
    bool Function()? isCancelled,
  }) async {
    if (downloadWarning case final error?) {
      onCompanionWarning?.call(
        AppL10n.strings.libraryDomain.companionSemanticName,
        error,
      );
    }
    return const MirrorDownloadOutcome();
  }

  @override
  Future<LibraryUpdateCheckResult> checkForUpdate() async {
    if (checkError case final error?) throw error;
    return LibraryUpdateCheckResult(
      dbPath: p.join(dataDir, 'books', 'seforim.db'),
      semanticStatus: status,
      plan: dbUpdate
          ? LibraryUpdatePlan.delta(
              localVersion: 30, targetVersion: 31, steps: const [])
          : null,
    );
  }

  @override
  Future<ExternalUpdateNoticeData?> pendingReindexRequest(
          {String? dbPath}) async =>
      null;

  @override
  Future<int> peekLatestOnlineVersion() async => 0;

  @override
  Future<Set<CompanionAsset>> peekPendingCompanions() async => const {};

  @override
  Future<bool> peekPendingSemanticSearch() async {
    peeks++;
    return semanticPeek;
  }

  @override
  Future<bool> isReadableMirrorCurrent() async => false;

  @override
  Future<int?> peekedDownloadBytesBound() async => null;

  @override
  Future<Set<int>> applyUpdate(
    LibraryUpdateCheckResult check, {
    void Function(LibraryApplyProgress progress)? onProgress,
    void Function(String assetName, Object error)? onCompanionWarning,
    void Function(Object error)? onStateWarning,
    void Function(String dbPath)? onLibraryLocationNotSet,
    void Function(String reason)? onLibraryLocationFailure,
    bool Function()? isCancelled,
    bool useFullDownloadFallback = false,
    void Function(String message)? onLog,
  }) async {
    applies++;
    onApply?.call();
    if (warning case final error?) {
      onCompanionWarning?.call(
        AppL10n.strings.libraryDomain.companionDictionaryName,
        error,
      );
    }
    return {};
  }
}

const _clear = SmartSearchStatus(SmartSearchState.notInUse);
const _unsupported = SmartSearchStatus(SmartSearchState.unsupported);
const _unverified = SmartSearchStatus(SmartSearchState.unverified);

const _open = [SmartSearchFact.unsupported, SmartSearchFact.unverified];

GuidanceFacts _facts(
  SmartSearchFact fact, {
  bool? online = true,
  LibraryStatusFact library = LibraryStatusFact.upToDate,
}) =>
    GuidanceFacts(
      smartSearch: fact,
      online: online,
      libraryStatus: library,
      appProof: OnlineProof.proven,
      libraryProof: OnlineProof.proven,
      pluginsProof: OnlineProof.proven,
    );

void main() {
  group('הכוונת הבית', () {
    test('נקי: "הכול מעודכן" כבעבר', () {
      final g = deriveHomeGuidance(_facts(SmartSearchFact.clear));
      expect(g.primary, GuidancePrimary.upToDate);
      expect(g.smartSearch, SmartSearchFact.clear);
    });

    for (final fact in _open) {
      for (final online in [true, false]) {
        test('$fact online=$online אינו "מעודכן"', () {
          final g = deriveHomeGuidance(_facts(fact, online: online));
          expect(g.primary, GuidancePrimary.smartSearch);
          expect(g.smartSearch, fact);
          expect(g.secondary,
              online ? GuidanceSecondary.none : GuidanceSecondary.offlineHint);
          expect(g.hereItems, isEmpty);
        });
      }

      test('$fact: האריח אינו "מעודכנת"', () {
        final f = _facts(fact);
        expect(deriveTileStatus(GuidanceItem.library, f),
            TileStatus.smartSearchOpen);
        expect(deriveTileStatus(GuidanceItem.app, f), TileStatus.upToDate);
      });

      test('$fact: עדכון ספרייה קודם, והחיפוש החכם אינו מוצג כגיבור', () {
        final g = deriveHomeGuidance(
            _facts(fact, library: LibraryStatusFact.updateAvailable));
        expect(g.primary, GuidancePrimary.updateHere);
        expect(g.smartSearch, SmartSearchFact.clear);
      });
    }

    test('כשל חלקי בבדיקה ברשת עדיין גובר', () {
      final g = deriveHomeGuidance(const GuidanceFacts(
        smartSearch: SmartSearchFact.unverified,
        online: true,
        appProof: OnlineProof.proven,
        libraryProof: OnlineProof.failed,
        pluginsProof: OnlineProof.proven,
      ));
      expect(g.primary, GuidancePrimary.checkFailed);
    });

    test('אוצריא כאן חדשה מהכונן: החיפוש החכם הפתוח נאמר, לא נבלע', () {
      GuidanceFacts newer(SmartSearchFact fact) => GuidanceFacts(
            otzariaStatus: AppStatusFact.installedIsNewer,
            smartSearch: fact,
            online: true,
            appProof: OnlineProof.proven,
            libraryProof: OnlineProof.proven,
            pluginsProof: OnlineProof.proven,
          );
      final open = deriveHomeGuidance(newer(SmartSearchFact.unsupported));
      expect(open.primary, GuidancePrimary.newerHereThanDrive);
      expect(open.smartSearch, SmartSearchFact.unsupported);
      final clear = deriveHomeGuidance(newer(SmartSearchFact.clear));
      expect(clear.smartSearch, SmartSearchFact.clear);
    });

    test('ספרייה בשגיאה: הדף שלה מסביר, לא החיפוש החכם', () {
      final g = deriveHomeGuidance(_facts(SmartSearchFact.unsupported,
          library: LibraryStatusFact.error));
      expect(g.primary, GuidancePrimary.attention);
      expect(g.smartSearch, SmartSearchFact.clear);
    });
  });

  group('קונטרולר הספרייה', () {
    late Directory temporary;
    late LibraryModuleController controller;
    late _StatusManager manager;

    setUp(() async {
      temporary = await Directory.systemTemp.createTemp('smart-search-state-');
      AppLogger.resetForTest();
      await AppLogger.init(temporary.path);
    });

    tearDown(() async {
      controller.dispose();
      await AppLogger.maybeInstance?.flush();
      AppLogger.resetForTest();
      AppL10n.use(AppLanguage.hebrew);
      await deleteTempDir(temporary);
    });

    Future<void> check(
      SmartSearchStatus? status, {
      SemanticDownloadPreference preference = SemanticDownloadPreference.ask,
      String? mirroredAppVersion,
    }) async {
      manager = _StatusManager(temporary.path, status);
      controller = LibraryModuleController(
        dataDir: temporary.path,
        manager: manager,
        mirroredOtzariaUpdate: () async => mirroredAppVersion,
      )..semanticPreference = preference;
      await controller.checkForUpdate();
    }

    test('אוצריא מתקינה בעצמה, או שהחיפוש החכם לא בשימוש: מעודכן', () async {
      await check(_clear);
      expect(controller.status, LibraryModuleStatus.upToDate);
      expect(controller.semanticAllClear, isTrue);
      expect(controller.semanticOpen, isFalse);
      expect(controller.semanticNote, isNull);
      expect(smartSearchFactOf(controller), SmartSearchFact.clear);
    });

    for (final (name, status, fact) in [
      ('needs a newer Otzaria', _unsupported, SmartSearchFact.unsupported),
      ('check failed', _unverified, SmartSearchFact.unverified),
      ('check did not run', null, SmartSearchFact.unverified),
    ]) {
      for (final language in AppLanguage.values) {
        test('$name ($language): לא "מעודכן", עם הסבר', () async {
          AppL10n.use(language);
          await check(status);
          final t = AppL10n.strings.libraryDomain;
          expect(controller.status, LibraryModuleStatus.upToDate,
              reason: 'המסד עצמו מעודכן');
          expect(controller.semanticAllClear, isFalse);
          expect(controller.semanticOpen, isTrue);
          expect(
              controller.semanticNote,
              fact == SmartSearchFact.unsupported
                  ? t.semanticIncompatibleUpdateOtzaria
                  : t.semanticStatusCheckFailed);
          expect(smartSearchFactOf(controller), fact);
          expect(
              deriveHomeGuidance(_facts(smartSearchFactOf(controller))).primary,
              GuidancePrimary.smartSearch);
        });
      }
    }

    for (final status in [_unsupported, _unverified]) {
      test('אוצריא חדשה בכונן (${status.state.name}): קודם היא, ואז בדיקה חדשה',
          () async {
        await check(status, mirroredAppVersion: '0.10.4');
        expect(controller.awaitsOtzariaUpdate, isTrue);
        expect(
            controller.semanticNote,
            AppL10n.strings.libraryDomain
                .libraryNeedsOtzariaUpdateFromDrive('0.10.4'));

        manager.status = _clear;
        await controller.checkForUpdate(fresh: true);
        expect(controller.awaitsOtzariaUpdate, isFalse);
        expect(controller.semanticAllClear, isTrue);
      });
    }

    test('semanticWaitsForApp: רק כשהחיפוש החכם הוא שמחכה לאוצריא', () async {
      await check(_unsupported, mirroredAppVersion: '0.10.4');
      expect(controller.semanticWaitsForApp, isTrue);

      manager.status = _clear;
      await controller.checkForUpdate(fresh: true);
      expect(controller.semanticWaitsForApp, isFalse);

      manager.status = _unverified;
      await controller.checkForUpdate(fresh: true);
      expect(controller.semanticWaitsForApp, isTrue);

      manager.status = SmartSearchStatus(SmartSearchState.unverified,
          error: StateError('x'));
      await controller.checkForUpdate(fresh: true);
      expect(controller.semanticWaitsForApp, isFalse);

      manager
        ..status = _unsupported
        ..dbUpdate = true;
      await controller.checkForUpdate(fresh: true);
      expect(controller.semanticWaitsForApp, isFalse);
    });

    test('בדיקה שנכשלה אינה מפנה לעדכון אוצריא', () async {
      await check(
        SmartSearchStatus(SmartSearchState.unverified, error: StateError('x')),
        mirroredAppVersion: '0.10.4',
      );
      expect(controller.awaitsOtzariaUpdate, isFalse);
      expect(controller.semanticNote,
          AppL10n.strings.libraryDomain.semanticStatusCheckFailed);
    });

    group('בדיקה ברשת', () {
      for (final (preference, offered, update) in [
        (SemanticDownloadPreference.ask, true, false),
        (SemanticDownloadPreference.always, false, true),
        (SemanticDownloadPreference.never, false, false),
      ]) {
        test('קבצים חדשים באתר, $preference', () async {
          await check(_clear, preference: preference);
          manager.semanticPeek = true;
          await controller.checkOnline();
          expect(manager.peeks,
              preference == SemanticDownloadPreference.never ? 0 : 1);
          expect(controller.onlineSemanticOffer, offered);
          expect(controller.hasOnlineUpdate, update);
          expect(controller.onlinePendingCompanionNames,
              update ? isNotEmpty : isEmpty);
        });
      }

      test('אין קבצים חדשים: אין הצעה', () async {
        await check(_clear);
        await controller.checkOnline();
        expect(controller.semanticChecked, isTrue);
        expect(controller.shouldOfferSemanticDownload, isFalse);
        expect(controller.libraryDownloadPending, isFalse);
        expect(controller.onlineSemanticOffer, isFalse);
      });

      test('חיפוש חכם שטרם פורסם אינו כשל הורדה', () async {
        await check(_clear, preference: SemanticDownloadPreference.always);
        manager.downloadWarning = const SemanticNotPublishedException(30);
        await controller.download(includeSemanticSearch: true);
        expect(controller.semanticDownloadFailed, isFalse);
        expect(controller.hasDownloadFailures, isFalse);
      });

      test('בדיקה מקומית חדשה אינה מוחקת את תשובת הרשת', () async {
        await check(_clear);
        manager.semanticPeek = true;
        await controller.checkOnline();
        manager.status = _unsupported;
        await controller.checkForUpdate(fresh: true);
        expect(controller.semanticChecked, isTrue);
        expect(controller.onlineSemanticPending, isTrue);
      });
    });

    group('סוף ההחלה', () {
      Future<void> checkWithUpdate() async {
        await check(_clear);
        manager.dbUpdate = true;
        await controller.checkForUpdate(fresh: true);
      }

      test('הצלחה מלאה: בלי הערה', () async {
        await checkWithUpdate();
        manager.onApply = () => manager.dbUpdate = false;
        await controller.update();
        expect(controller.status, LibraryModuleStatus.upToDate);
        expect(controller.applyNote, isNull);
        expect(controller.errorMessage, isNull);
        expect(controller.semanticAllClear, isTrue);
      });

      test('המסד עודכן והחיפוש החכם לא נבדק: נאמר, בלי שגיאה אדומה', () async {
        await checkWithUpdate();
        manager.onApply = () => manager
          ..dbUpdate = false
          ..status = _unverified;
        await controller.update();
        expect(controller.status, LibraryModuleStatus.upToDate);
        expect(controller.errorMessage, isNull);
        expect(controller.applyNote,
            AppL10n.strings.libraryDomain.semanticStatusCheckFailed);
        expect(controller.lastApplyCompleted, isTrue);
      });

      test('חיפוש חכם שדורש אוצריא חדשה אחרי ההחלה: הערה, לא "הושלם"',
          () async {
        await checkWithUpdate();
        manager.onApply = () => manager
          ..dbUpdate = false
          ..status = _unsupported;
        await controller.update();
        expect(controller.applyNote,
            AppL10n.strings.libraryDomain.semanticIncompatibleUpdateOtzaria);
      });

      test('הבדיקה שאחרי ההחלה נכשלה: "לא אומת", לא הצלחה שקטה', () async {
        await checkWithUpdate();
        manager.onApply = () => manager.checkError = StateError('db is locked');
        final port = LibraryModulePort(controller);
        expect(await port.apply(), LibraryApplyResult.appliedWithNote);
        expect(controller.lastApplyCompleted, isTrue);
        expect(controller.applyNote,
            AppL10n.strings.libraryDomain.semanticStatusCheckFailed);
        expect(port.applyNote, controller.applyNote);
      });

      test('כשל של קובץ נלווה: הסיבה מוצגת, לא רק "נכשלה"', () async {
        await checkWithUpdate();
        final t = AppL10n.strings.libraryDomain;
        manager.warning = StateError('no room');
        await controller.update();
        expect(controller.errorMessage,
            contains(t.companionsInstallFailed(t.companionDictionaryName)));
        expect(controller.errorMessage,
            contains('${t.companionDictionaryName}: no room'));
        expect(controller.errorMessage, isNot(contains('Bad state')));
      });
    });
  });

  group('עדכון כאן אחרי אוצריא חדשה', () {
    late Directory temporary;

    setUp(() async {
      temporary = await Directory.systemTemp.createTemp('smart-search-flow-');
      AppLogger.resetForTest();
      await AppLogger.init(temporary.path);
    });

    tearDown(() async {
      await AppLogger.maybeInstance?.flush();
      AppLogger.resetForTest();
      await deleteTempDir(temporary);
    });

    Future<(UpdateHereTask, LibraryModuleController)> run(
      SmartSearchStatus status,
    ) async {
      final manager = _StatusManager(temporary.path, status);
      final library = LibraryModuleController(
        dataDir: temporary.path,
        manager: manager,
      );
      addTearDown(library.dispose);
      await library.checkForUpdate();
      library.awaitsOtzariaUpdate = true;
      final host = _FlowHost();
      addTearDown(host.tasks.dispose);
      await UpdateHereFlow(
        app: _FlowApp(),
        library: LibraryModulePort(library),
        plugins: _FlowPlugins(),
        host: host,
      ).run(const [GuidanceItem.app, GuidanceItem.library]);
      return (host.tasks.updateTask!, library);
    }

    test('הספרייה מעודכנת והחיפוש החכם פתוח: דילוג עם הסיבה, לא וי שקט',
        () async {
      final (task, library) = await run(_unsupported);
      expect(library.status, LibraryModuleStatus.upToDate);
      expect(task.phase, UpdateHereTaskPhase.done);
      expect(task.outcomes[GuidanceItem.library], StageOutcome.skipped);
      expect(task.libraryNote,
          AppL10n.strings.libraryDomain.semanticIncompatibleUpdateOtzaria);
    });

    test('אחרי התקנת אוצריא החיפוש החכם נבדק שוב לפני המסד', () async {
      final manager = _StatusManager(temporary.path, _unsupported)
        ..dbUpdate = true;
      manager.onApply = () {
        expect(manager.status, _clear);
        manager.dbUpdate = false;
      };
      final library = LibraryModuleController(
        dataDir: temporary.path,
        manager: manager,
        mirroredOtzariaUpdate: () async => '0.10.4',
      );
      addTearDown(library.dispose);
      await library.checkForUpdate();
      final app = _FlowApp(onInstall: () {
        expect(manager.status, _unsupported);
        manager.status = _clear;
      });
      final host = _FlowHost();
      addTearDown(host.tasks.dispose);
      await UpdateHereFlow(
        app: app,
        library: LibraryModulePort(library),
        plugins: _FlowPlugins(),
        host: host,
      ).run(const [GuidanceItem.app, GuidanceItem.library]);
      expect(host.tasks.updateTask!.stages,
          [GuidanceItem.app, GuidanceItem.library]);
      expect(host.tasks.updateTask!.phase, UpdateHereTaskPhase.done);
      expect(manager.applies, 1);
      expect(library.semanticAllClear, isTrue);
    });

    test('החיפוש החכם סגור: דילוג בלי הערה, כבעבר', () async {
      final (task, _) = await run(_clear);
      expect(task.outcomes[GuidanceItem.library], StageOutcome.skipped);
      expect(task.libraryNote, isNull);
    });
  });

  group('מסכים', () {
    final he = stringsOf();

    for (final language in AppLanguage.values) {
      final s = stringsOf(language);
      final titles = {
        SmartSearchFact.unsupported: s.guide.smartSearchUnsupportedTitle,
        SmartSearchFact.unverified: s.guide.smartSearchUnverifiedTitle,
      };
      for (final fact in _open) {
        testWidgets('גיבור הבית $fact ($language)', (tester) async {
          const note = 'הסבר-לבדיקה';
          await pumpScreen(
            tester,
            HomePage(
              model: HomeViewModel(
                guidance: deriveHomeGuidance(_facts(fact, online: false)),
                installedVersion: '0.10.3',
                smartSearchNote: note,
                libraryTile: TileStatus.smartSearchOpen,
              ),
            ),
            language: language,
          );
          final hero = find.byKey(ShellKeys.hero);
          expect(find.descendant(of: hero, matching: find.text(titles[fact]!)),
              findsOneWidget);
          expect(find.descendant(of: hero, matching: find.text(note)),
              findsOneWidget);
          expect(find.text(s.guide.upToDateTitle), findsNothing);
          expect(find.text(s.guide.driveInstalledTitle), findsNothing);
          expect(find.text(s.guide.chipSmartSearchOpen), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      }
    }

    testWidgets('אוצריא כאן חדשה מהכונן: הגיבור אומר מה פתוח בחיפוש החכם',
        (tester) async {
      const note = 'הסבר-לבדיקה';
      await pumpScreen(
        tester,
        HomePage(
          model: HomeViewModel(
            guidance: deriveHomeGuidance(const GuidanceFacts(
              otzariaStatus: AppStatusFact.installedIsNewer,
              smartSearch: SmartSearchFact.unsupported,
              online: false,
            )),
            installedVersion: '0.10.4',
            driveAppVersion: '0.10.3',
            smartSearchNote: note,
            libraryTile: TileStatus.smartSearchOpen,
          ),
        ),
      );
      final hero = find.byKey(ShellKeys.hero);
      expect(
          find.descendant(of: hero, matching: find.text(note)), findsOneWidget);
      expect(
          find.descendant(
              of: hero,
              matching: find.byIcon(FluentIcons.checkmark_24_regular)),
          findsNothing);
    });

    testWidgets('דף הספרייה: שבב והסבר כשהחיפוש החכם פתוח', (tester) async {
      final temporary = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('smart-search-screen-'),
      ))!;
      addTearDown(() {
        try {
          temporary.deleteSync(recursive: true);
        } on FileSystemException {
          // best effort
        }
      });
      final manager = _StatusManager(temporary.path, _unsupported);
      final library = LibraryModuleController(
        dataDir: temporary.path,
        manager: manager,
      );
      addTearDown(library.dispose);
      await tester.runAsync(() async {
        AppLogger.resetForTest();
        await AppLogger.init(temporary.path);
        await library.checkForUpdate();
      });
      addTearDown(AppLogger.resetForTest);
      LibraryScreen screen() => LibraryScreen(
            library: library,
            otzariaIsRunning: false,
            isDownloading: false,
            onProcessStateChanged: () async => false,
            onCloseOtzaria: () async => true,
            onRequestReindex: () async {},
            onGoToSettings: () {},
          );
      await pumpScreen(tester, screen());
      expect(library.status, LibraryModuleStatus.upToDate);
      expect(find.text(he.guide.chipSmartSearchOpen), findsOneWidget);
      expect(find.text(he.pages.chipUpToDate), findsNothing);
      expect(find.byKey(ShellKeys.librarySemanticNote), findsOneWidget);
      expect(find.text(he.libraryDomain.semanticIncompatibleUpdateOtzaria),
          findsOneWidget);

      manager.status = _clear;
      await tester.runAsync(() => library.checkForUpdate(fresh: true));
      await tester.pumpWidget(wrap(screen()));
      expect(find.text(he.pages.chipUpToDate), findsOneWidget);
      expect(find.byKey(ShellKeys.librarySemanticNote), findsNothing);
    });
  });
}

class _FlowApp implements UpdateHereApp {
  _FlowApp({this.onInstall});

  final void Function()? onInstall;
  @override
  bool isInstalled = true;
  @override
  bool hasUpdateAvailable = true;
  @override
  bool elevatedAsOtherUser = false;
  @override
  String? adminAccount;
  @override
  String? versionToInstall = '0.10.4';
  @override
  String? errorMessage;
  @override
  bool needsElevation = false;
  @override
  bool canReinstall = false;

  @override
  Future<AppInstallOutcome> installWithWizard({
    bool cleanInstall = false,
  }) async {
    onInstall?.call();
    hasUpdateAvailable = false;
    return AppInstallOutcome.installed;
  }

  @override
  void stopWaiting() {}
}

class _FlowPlugins implements UpdateHerePlugins {
  @override
  List<String> get deliverableUpdates => const [];

  @override
  Future<void> deliver(void Function(List<PluginDelivery> rows) onRow) async {}
}

class _FlowHost implements UpdateHereHost {
  @override
  final tasks = ShellTasks();

  @override
  bool get isActive => true;

  @override
  Future<bool> isOtzariaRunning() async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected host call: ${invocation.memberName}');
}
