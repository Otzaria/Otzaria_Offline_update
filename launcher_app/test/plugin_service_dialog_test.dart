import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/plugins_module_controller.dart';
import 'package:launcher_app/src/screens/plugins/plugin_visuals.dart';
import 'package:plugins_manager/plugins_manager.dart';

import 'test_harness.dart';

const _installer = ServiceInstallerFile(
  os: 'windows',
  arch: 'x64',
  name: 'service.zip',
  size: 2048,
  sha256: 'beaf00f0beaf00f0beaf00f0beaf00f0beaf00f0beaf00f0beaf00f0beaf00f0',
  downloadUrl: '/download',
);
const _info = PluginServiceInfo(
  pluginId: 'p',
  serviceId: 'org.example.p',
  current: ServiceBuild(
    serviceVersion: '2.0.0',
    pluginVersion: '1.0.0',
    range: ServiceRange(min: '2.0.0'),
    installers: [_installer],
  ),
);

class _CachedService extends PluginsManager {
  _CachedService() : super(resolveMirrorDir: () async => 'unused');

  @override
  Future<PluginServiceInfo?> loadServiceInfo(String pluginId) async => _info;
}

class _Controller extends PluginsModuleController {
  _Controller() : super(mirrorRootDir: 'unused');

  late final detection = Completer<ServiceDetection>();
  late final installation = Completer<void>();
  final openedFiles = <ServiceInstallerFile>[];
  int sent = 0;

  @override
  Future<PluginServiceInfo?> serviceInfoOf(StorePlugin plugin) async => _info;

  @override
  Future<ServiceInstallerFile?> serviceInstallerOnDrive(
          PluginServiceInfo info) async =>
      _installer;

  @override
  Future<ServiceDetection> detectService(PluginServiceInfo info) =>
      detection.future;

  @override
  Future<void> installService(
      PluginServiceInfo info, ServiceInstallerFile file) {
    openedFiles.add(file);
    return installation.future;
  }

  @override
  Future<PluginInstallResult> directInstall(StorePlugin plugin) async {
    sent++;
    return const PluginInstallResult.ok();
  }
}

void main() {
  final t = stringsOf().plugins;
  final plugin = StorePlugin.fromApi(const {
    'id': 'p',
    'name': 'P',
    'version': '1.0.0',
    'hasService': true,
  }, 'https://otzaria.org');

  late _Controller controller;
  int pluginOnly = 0;
  setUp(() {
    controller = _Controller();
    pluginOnly = 0;
  });
  tearDown(() => controller.dispose());

  Future<void> open(WidgetTester tester, PluginCardState state) async {
    await pumpScreen(
        tester,
        Scaffold(
            body: PluginAction(
          controller: controller,
          plugin: plugin,
          state: state,
          primary: true,
          onInstall: () => pluginOnly++,
          onSave: () {},
        )));
    await tester.tap(find.text(t.serviceOptionsButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('waits for detection before offering plugin-only delivery',
      (tester) async {
    await open(tester, PluginCardState.update);
    expect(find.text(t.installInOtzariaButton), findsNothing);
    expect(find.text(t.serviceOpenArchive), findsNothing);

    controller.detection.complete(
        const ServiceDetection(ServiceDetectionStatus.compatible, '2.0.0'));
    await tester.pumpAndSettle();
    expect(find.text(t.serviceOpenArchive), findsNothing);
    await tester.tap(find.text(t.installInOtzariaButton));
    await tester.pumpAndSettle();
    expect(pluginOnly, 1);
    expect(controller.openedFiles, isEmpty);
  });

  testWidgets(
      'an installed plugin can open its selected service archive only after confirmation',
      (tester) async {
    controller.detection.complete(
        const ServiceDetection(ServiceDetectionStatus.incompatible, '1.0.0'));
    await open(tester, PluginCardState.installed);
    await tester.pumpAndSettle();
    expect(find.text(t.installInOtzariaButton), findsNothing);
    await tester.tap(find.text(t.serviceOpenArchive));
    await tester.pumpAndSettle();
    expect(controller.openedFiles, isEmpty);
    await tester.tap(find.text(stringsOf().common.cancel));
    await tester.pumpAndSettle();
    expect(controller.openedFiles, isEmpty);

    await tester.tap(find.text(t.serviceOpenArchive));
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.serviceOpenArchive).last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(controller.openedFiles, [_installer]);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text(t.serviceOptionsButton), findsWidgets);
    controller.installation.complete();
    await tester.pumpAndSettle();
    expect(find.text(t.serviceDetectedIncompatible('1.0.0', '2.0.0+')),
        findsOneWidget);
  });

  test(
      'the bundled service belongs to the plugin build selected for this computer',
      () async {
    final c = PluginsModuleController(
        mirrorRootDir: 'unused', manager: _CachedService());
    addTearDown(c.dispose);
    final newerPlugin = StorePlugin.fromApi(const {
      'id': 'p',
      'version': '2.0.0',
      'hasService': true,
    }, 'https://otzaria.org');
    expect(await c.serviceInfoOf(plugin), _info);
    expect(await c.serviceInfoOf(newerPlugin), isNull);
  });

  for (final status in ServiceDetectionStatus.values) {
    test('bulk delivery with service in state ${status.name}', () async {
      controller.detection.complete(ServiceDetection(status));
      final outcome = await controller.updateAll([plugin]);
      final compatible = status == ServiceDetectionStatus.compatible;
      expect(controller.sent, compatible ? 1 : 0);
      expect(outcome!.failed.map((f) => f.error),
          compatible ? isEmpty : [t.serviceNeedsManualInstall]);
      expect(controller.openedFiles, isEmpty);
    });
  }
}
