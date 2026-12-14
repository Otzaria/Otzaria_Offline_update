import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/services/after_launcher_update_store.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  final now = DateTime.utc(2026, 11, 30, 4);

  setUp(() => root = Directory.systemTemp.createTempSync('sync_continuation'));
  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  AfterLauncherUpdateStore onMachine(String key) =>
      AfterLauncherUpdateStore(root.path, machineKey: () async => key);

  File marker() => File(p.join(root.path, 'after_launcher_update.json'));

  test('combined continuation is bound to the same machine and account',
      () async {
    final store = onMachine('machine-a|account-a');
    expect(
        await store.save(AfterLauncherUpdate.synchronizeAll, now: now), isTrue);
    final json = jsonDecode(await marker().readAsString()) as Map;
    expect(json['machineKey'], 'machine-a|account-a');
    expect(
      await store.take(now: now.add(const Duration(minutes: 1))),
      AfterLauncherUpdate.synchronizeAll,
    );
    expect(await store.take(now: now), isNull);
    expect(await marker().exists(), isFalse);
  });

  for (final other in ['machine-b|account-a', 'machine-a|account-b']) {
    test('combined continuation is consumed without running on $other',
        () async {
      await onMachine('machine-a|account-a')
          .save(AfterLauncherUpdate.synchronizeAll, now: now);
      expect(await onMachine(other).take(now: now), isNull);
      expect(await marker().exists(), isFalse);
      expect(await onMachine('machine-a|account-a').take(now: now), isNull);
    });
  }

  for (final missing in [null, '', 17]) {
    test('combined marker with invalid machine identity $missing is refused',
        () async {
      await marker().writeAsString(jsonEncode({
        'then': 'synchronizeAll',
        'at': now.toIso8601String(),
        if (missing != null) 'machineKey': missing,
      }));
      expect(await onMachine('machine-a|account-a').take(now: now), isNull);
      expect(await marker().exists(), isFalse);
    });
  }

  for (final then in [
    AfterLauncherUpdate.download,
    AfterLauncherUpdate.updateHere,
  ]) {
    test('legacy ${then.name} does not require or resolve a machine identity',
        () async {
      final store = AfterLauncherUpdateStore(
        root.path,
        machineKey: () => throw StateError('must not resolve legacy identity'),
      );
      expect(await store.save(then, now: now), isTrue);
      final json = jsonDecode(await marker().readAsString()) as Map;
      expect(json.containsKey('machineKey'), isFalse);
      expect(await store.take(now: now), then);
    });
  }

  test('combined intent expires with the existing ten-minute bound', () async {
    final store = onMachine('same');
    await store.save(AfterLauncherUpdate.synchronizeAll, now: now);
    expect(
      await store.take(now: now.add(const Duration(minutes: 11))),
      isNull,
    );
    expect(await marker().exists(), isFalse);
  });

  test('unavailable identity never creates or resumes combined intent',
      () async {
    final store = AfterLauncherUpdateStore(
      root.path,
      machineKey: () async => throw StateError('identity unavailable'),
    );
    expect(await store.save(AfterLauncherUpdate.synchronizeAll, now: now),
        isFalse);
    expect(await marker().exists(), isFalse);
    await onMachine('same').save(AfterLauncherUpdate.synchronizeAll, now: now);
    expect(await store.take(now: now), isNull);
    expect(await marker().exists(), isFalse);
  });

  test('empty identity does not create a combined marker', () async {
    expect(
      await onMachine('').save(AfterLauncherUpdate.synchronizeAll, now: now),
      isFalse,
    );
    expect(await marker().exists(), isFalse);
  });
}
