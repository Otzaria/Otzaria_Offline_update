import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/online_check.dart';
import 'package:launcher_app/src/controllers/plugins_module_controller.dart';
import 'package:launcher_app/src/screens/home/home_view_model.dart';
import 'package:launcher_app/src/services/app_logger.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:plugins_manager/plugins_manager.dart';

import 'test_support.dart';

class _OutcomeManager extends PluginsManager {
  _OutcomeManager(
    String dir,
    this.outcome, {
    this.events = const [],
    this.peek = _offline,
  }) : super(resolveMirrorDir: () async => dir);

  static PluginsOnlineStatus _offline() =>
      throw const PluginStoreException('אין רשת');

  final PluginsOnlineStatus Function() peek;
  int peeks = 0;

  @override
  Future<PluginsOnlineStatus> peekOnlineUpdates({
    List<String> appVersions = const [],
  }) async {
    peeks++;
    return peek();
  }

  final PluginSyncOutcome outcome;
  final List<PluginSyncProgress> events;

  @override
  Future<PluginSyncOutcome> sync({
    List<String> appVersions = const [],
    void Function(PluginSyncProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    events.forEach(onProgress ?? (_) {});
    return outcome;
  }
}

PluginSyncOutcome _outcome({
  List<String> failed = const [],
  List<String> incompleteMedia = const [],
  StorageFullException? storageFailure,
  bool cancelled = false,
}) =>
    PluginSyncOutcome(
      catalog: PluginCatalog.empty,
      fetched: 1,
      skipped: 0,
      failed: failed,
      incompleteMedia: incompleteMedia,
      pendingPlugins: {
        for (final name in [...failed, ...incompleteMedia]) name: name
      },
      storageFailure: storageFailure,
      cancelled: cancelled,
    );

void main() {
  late Directory temporary;
  late PluginsModuleController controller;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('plugins-outcome-');
    AppLogger.resetForTest();
    await AppLogger.init(temporary.path);
  });

  tearDown(() async {
    controller.dispose();
    await AppLogger.maybeInstance?.flush();
    AppLogger.resetForTest();
    await deleteTempDir(temporary);
  });

  /// [before] הוא מה שהבדיקה הקלה הוכיחה לפני הסנכרון.
  Future<void> syncWith(
    PluginSyncOutcome outcome, {
    required PluginsOnlineStatus before,
  }) async {
    controller = PluginsModuleController(
      mirrorRootDir: temporary.path,
      manager: _OutcomeManager(temporary.path, outcome),
    )
      ..onlineStatus = before
      ..onlineCheckedAt = DateTime.now();
    await controller.sync(isCancelled: () => outcome.cancelled);
  }

  bool provenUpToDate() => provenUpToDateOnline(
        checkedAt: controller.onlineCheckedAt,
        error: controller.onlineCheckError,
        hasUpdate: controller.hasCatalogOnlineUpdate,
      );

  const hasUpdates = PluginsOnlineStatus(updatedPlugins: ['a'], totalOnline: 1);

  test('סנכרון נקי מאפס את התשובה הישנה של הבדיקה ברשת', () async {
    await syncWith(_outcome(), before: hasUpdates);
    expect(controller.onlineStatus?.hasUpdates, isFalse);
    expect(provenUpToDate(), isTrue);
  });

  for (final (name, outcome) in [
    (
      'כשל אחסון',
      _outcome(storageFailure: const StorageFullException(dir: 'E:'))
    ),
    ('ביטול', _outcome(cancelled: true)),
  ]) {
    test('$name: התשובה שהייתה "יש עדכונים" נשמרת', () async {
      await syncWith(outcome, before: hasUpdates);
      expect(controller.onlineStatus?.hasUpdates, isTrue);
    });

    test('$name: הוכחת "אין שינוי" קודמת מבוטלת, ואין דילוג בהורדה הבאה',
        () async {
      await syncWith(outcome, before: PluginsOnlineStatus.empty);
      expect(provenUpToDate(), isFalse);
    });
  }

  group('ספירה מחדש אחרי סנכרון חלקי', () {
    const thirteen = PluginsOnlineStatus(
      newPlugins: ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l'],
      updatedPlugins: ['m'],
      totalOnline: 13,
    );
    const oneLeft = PluginsOnlineStatus(missingPlugins: ['a'], totalOnline: 13);
    final checkedBefore = DateTime(2026);

    Future<_OutcomeManager> sync(
      PluginSyncOutcome outcome, {
      required PluginsOnlineStatus Function() peek,
      bool Function()? isCancelled,
    }) async {
      final manager = _OutcomeManager(temporary.path, outcome, peek: peek);
      controller = PluginsModuleController(
        mirrorRootDir: temporary.path,
        manager: manager,
      )
        ..onlineStatus = thirteen
        ..onlineCheckedAt = checkedBefore;
      await controller.sync(isCancelled: isCancelled);
      return manager;
    }

    int shown() => onlinePluginChangesOf(controller.onlineStatus);

    for (final (name, outcome) in [
      ('תוסף שלא ירד', _outcome(failed: ['a'])),
      ('כשל מדיה', _outcome(incompleteMedia: ['a'])),
    ]) {
      test('$name: נספר רק מה שעוד חסר, בלי בקשת רשת נוספת', () async {
        final manager = await sync(outcome, peek: _OutcomeManager._offline);
        expect(manager.peeks, 0);
        expect(shown(), 1);
        expect(controller.onlineCheckedAt!.isAfter(checkedBefore), isTrue);
      });
    }

    test('כשל אחסון: בדיקה חוזרת כוללת גם תוספים שטרם התחילו לרדת', () async {
      await sync(
        _outcome(storageFailure: const StorageFullException(dir: 'E:')),
        peek: () => oneLeft,
      );
      expect(shown(), 1);
    });

    test('הבדיקה החוזרת נכשלה: התשובה הקודמת נשארת', () async {
      await sync(
        _outcome(storageFailure: const StorageFullException(dir: 'E:')),
        peek: _OutcomeManager._offline,
      );
      expect(shown(), 13);
      expect(controller.onlineCheckedAt, checkedBefore);
      expect(controller.status, isNot(PluginsModuleStatus.error));
    });

    test('בדיקה חוזרת ריקה אינה מסתירה סנכרון שנכשל', () async {
      await sync(
        _outcome(storageFailure: const StorageFullException(dir: 'E:')),
        peek: () => PluginsOnlineStatus.empty,
      );
      expect(shown(), 0);
      expect(provenUpToDate(), isFalse);
    });

    test('סנכרון שבוטל אינו שואל את האתר שוב', () async {
      final manager =
          await sync(_outcome(cancelled: true), peek: () => oneLeft);
      expect(manager.peeks, 0);
      expect(shown(), 13);
    });

    test('ביטול בזמן הבדיקה החוזרת: התשובה הקודמת נשארת', () async {
      var cancelled = false;
      final manager = await sync(
        _outcome(storageFailure: const StorageFullException(dir: 'E:')),
        peek: () {
          cancelled = true;
          return oneLeft;
        },
        isCancelled: () => cancelled,
      );
      expect(manager.peeks, 1);
      expect(shown(), 13);
      expect(controller.onlineCheckedAt, checkedBefore);
    });
  });

  test('כשל אחסון מהסנכרון: סיבה מובנית וכשל', () async {
    await syncWith(
      _outcome(storageFailure: const StorageFullException(dir: 'E:')),
      before: hasUpdates,
    );
    expect(controller.storageFull, isTrue);
    expect(controller.lastSyncFailed, isTrue);
  });

  test('כשל מדיה אינו כשל התקנה של תוסף', () async {
    await syncWith(_outcome(incompleteMedia: ['a']), before: hasUpdates);
    expect(controller.lastSyncFailed, isFalse);
  });

  test('כל תוסף שירד נרשם ביומן עם גודל, משך ומהירות', () async {
    controller = PluginsModuleController(
      mirrorRootDir: temporary.path,
      manager: _OutcomeManager(
        temporary.path,
        _outcome(),
        events: const [
          PluginSyncProgress(
            phase: PluginSyncPhase.pluginFinished,
            message: 'בונה סוגיות',
            bytes: 3 * 1024 * 1024,
            elapsed: Duration(seconds: 2),
          ),
        ],
      ),
    );
    await controller.sync();
    await AppLogger.instance.flush();

    final log = await File(AppLogger.instance.filePath).readAsString();
    expect(log, contains('תוסף בונה סוגיות: 3 MB ב־2.0 שנ׳ (1.5 MB/s)'));
    expect(log, matches(RegExp(r'אזהרות, 3 MB ב־\d+\.\d שנ׳')));
  });
}
