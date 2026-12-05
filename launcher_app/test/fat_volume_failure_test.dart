import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/download_plan.dart';
import 'package:launcher_app/src/screens/tasks/download_task_view.dart';
import 'package:launcher_app/src/shell/download_failure.dart';
import 'package:launcher_app/src/shell/shell_tasks.dart';
import 'package:launcher_app/src/widgets/widgets_exports.dart'
    show ActionButton;
import 'package:library_manager/library_manager.dart'
    show FileTooLargeForVolumeException;
import 'package:otzaria_l10n/otzaria_l10n.dart';

import 'test_harness.dart';

void main() {
  DownloadFailure classify(
    String error, {
    Object? cause,
    bool fat = true,
    int? free,
  }) =>
      classifyDownloadFailure(
        failed: const [MirrorComponent.library],
        errors: {MirrorComponent.library: error},
        causes: {MirrorComponent.library: cause},
        shabbat: false,
        isFatVolume: (_) => fat,
        freeBytesFor: (_) => free,
      );

  final fullError = FileSystemException(
    'write failed',
    r'E:\mirror\seforim.db.new',
    OSError('disk full', Platform.isWindows ? 112 : 28),
  );

  test('החריג המוגדר-סוג: כונן FAT, בלי תלות בנוסח ההודעה', () {
    final failure = classify(
      'x',
      cause: const FileTooLargeForVolumeException.at(r'E:\mirror', 'x'),
    );
    expect(failure.kind, DownloadFailureKind.fatVolume);
    expect(failure.dir, r'E:\mirror');
  });

  test('"הכונן מלא" בכונן FAT עם מקום פנוי: מגבלת פורמט', () {
    final failure = classify(
      fullError.toString(),
      cause: fullError,
      free: 8 << 30,
    );
    expect(failure.kind, DownloadFailureKind.fatVolume);
  });

  test('"הכונן מלא" בכונן FAT שבאמת התמלא: נשאר "אין מקום"', () {
    final failure = classify(
      fullError.toString(),
      cause: fullError,
      free: 1 << 20,
    );
    expect(failure.kind, DownloadFailureKind.diskSpace);
  });

  test('גודל קובץ אינו מוכיח FAT כשהכונן נותק או שסוגו לא ידוע', () {
    final failure = classify(
      'file too large',
      cause: const FileTooLargeForVolumeException.at(r'E:\mirror', 'x'),
      fat: false,
    );
    expect(failure.kind, DownloadFailureKind.other);
  });

  test('מדידת מקום שנכשלה אינה הוכחה למגבלת FAT', () {
    final failure = classify(fullError.toString(), cause: fullError);
    expect(failure.kind, DownloadFailureKind.diskSpace);
  });

  test('כונן מנותק או סוג לא ידוע אינו מסווג כ-FAT', () {
    final failure =
        classify(fullError.toString(), cause: fullError, fat: false);
    expect(failure.kind, DownloadFailureKind.diskSpace);
  });

  test('"הכונן מלא" בכונן שאינו FAT: נשאר "אין מקום"', () {
    final failure = classify(
      fullError.toString(),
      cause: fullError,
      fat: false,
      free: 8 << 30,
    );
    expect(failure.kind, DownloadFailureKind.diskSpace);
  });

  for (final language in AppLanguage.values) {
    testWidgets(
        'FAT explains copying to another drive without conversion: $language',
        (tester) async {
      final progress = ValueNotifier(0);
      addTearDown(progress.dispose);
      var homes = 0;
      final t = stringsOf(language).task;
      await pumpScreen(
        tester,
        DownloadTaskView(
          task: const DownloadTask(
            phase: DownloadTaskPhase.failed,
            failure: DownloadFailure(DownloadFailureKind.fatVolume,
                dir: r'E:\OtzariaData'),
          ),
          progress: progress,
          snapshot: () => const DownloadSnapshot(),
          actions: DownloadTaskActions(
            onAnswer: (_) {},
            onCancel: () {},
            onRetry: () {},
            onHome: () => homes++,
            onHere: () {},
          ),
        ),
        language: language,
        size: const Size(760, 1100),
      );
      expect(find.text(t.fatTitle), findsOneWidget);
      expect(find.textContaining(t.fatManualHint), findsOneWidget);
      expect(find.byType(ActionButton), findsOneWidget);
      await tester.tap(find.text(t.backHome));
      expect(homes, 1);
      expect(tester.takeException(), isNull);
    });
  }
}
