import 'dart:io';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:plugins_manager/plugins_manager.dart';

import '../../controllers/plugins_module_controller.dart';
import '../../services/byte_size.dart';
import '../../theme/theme_exports.dart';
import '../../widgets/widgets_exports.dart';
import '../store_kit/store_kit.dart';

/// "אפשרויות הורדה" של האתר לתוסף שדורש שירות חיצוני — באותו סדר: אזהרה,
/// גרסאות, מצב השירות במחשב הזה, התקנת השירות (כולל התוסף) והתוסף בלבד.
Future<void> showPluginServiceDialog({
  required BuildContext context,
  required PluginsModuleController controller,
  required StorePlugin plugin,
  required VoidCallback onInstallPlugin,
}) =>
    showDialog<void>(
      context: context,
      builder: (_) => _PluginServiceDialog(
        controller: controller,
        plugin: plugin,
        onInstallPlugin: onInstallPlugin,
      ),
    );

class _PluginServiceDialog extends StatefulWidget {
  const _PluginServiceDialog({
    required this.controller,
    required this.plugin,
    required this.onInstallPlugin,
  });

  final PluginsModuleController controller;
  final StorePlugin plugin;
  final VoidCallback onInstallPlugin;

  @override
  State<_PluginServiceDialog> createState() => _PluginServiceDialogState();
}

class _PluginServiceDialogState extends State<_PluginServiceDialog> {
  bool _loaded = false;
  bool _installing = false;
  PluginServiceInfo? _info;
  ServiceDetection? _detection;
  bool _onDrive = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final controller = widget.controller;
    final info = await controller.serviceInfoOf(widget.plugin);
    final onDrive =
        info != null && await controller.serviceInstallerOnDrive(info);
    if (!mounted) return;
    setState(() {
      _info = info;
      _onDrive = onDrive;
      _loaded = true;
    });
    if (info == null) return;
    final detection = await controller.detectService(info);
    if (mounted) setState(() => _detection = detection);
  }

  Future<void> _install(PluginServiceInfo info) async {
    final t = context.strings.plugins;
    final confirmed = await showWarningDialog(
      context: context,
      title: t.serviceInstallConfirmTitle,
      content: t.serviceWarning,
      confirmText: t.serviceInstallConfirmButton,
    );
    if (!confirmed || !mounted) return;
    setState(() => _installing = true);
    try {
      await widget.controller.installService(info);
      final detection = await widget.controller.detectService(info);
      if (mounted) setState(() => _detection = detection);
      UiSnack.showSuccess(
        Platform.isMacOS
            ? t.serviceInstallOpenedSnack
            : t.serviceInstallDoneSnack,
      );
    } on PluginServiceInstallException catch (e) {
      UiSnack.showError(t.serviceInstallFailedSnack(e.message));
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.strings.plugins;
    final info = _info;
    final status = _detection?.status;
    // כמו באתר: שירות תואם — מספיק התוסף; ישן מדי — רק המתקין; אחרת שניהם.
    final showInstaller =
        info != null && status != ServiceDetectionStatus.compatible;
    final showPluginOnly = status != ServiceDetectionStatus.incompatible;

    return AppDialog.custom(
      title: t.serviceOptionsButton,
      width: 560,
      customContent: Flexible(
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                widget.plugin.name,
                style: AppTextStyles.dialogBody.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: AppTokens.spaceMD),
              NoticeBanner(
                kind: NoticeKind.warning,
                leading: const IconTile(
                  icon: FluentIcons.warning_24_regular,
                  tone: IconTileTone.error,
                ),
                title: t.serviceSectionTitle,
                body: t.serviceWarning,
              ),
              if (!_loaded)
                const Padding(
                  padding: EdgeInsets.all(AppTokens.spaceLG),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (info == null)
                Padding(
                  padding: const EdgeInsets.only(top: AppTokens.spaceMD),
                  child: Text(t.serviceInfoUnavailable),
                )
              else ...[
                const SizedBox(height: AppTokens.spaceMD),
                Text(
                  t.serviceVersionsLine(
                    info.current.serviceVersion,
                    info.current.pluginVersion,
                    _rangeText(info.current.range),
                  ),
                  style: AppTextStyles.meta.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: AppTokens.spaceMD),
                _detectionNote(context, info),
              ],
              if (showInstaller) ...[
                StoreSectionTitle(t.serviceInstallButton),
                ..._installers(context, info),
              ],
              if (showPluginOnly) ...[
                StoreSectionTitle(t.servicePluginOnlyTitle),
                if (info?.current.range != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppTokens.spaceSM),
                    child: Text(
                      t.servicePluginOnlyBody(_rangeText(info!.current.range)),
                    ),
                  ),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: ActionButton.outlined(
                    text: t.installInOtzariaButton,
                    icon: FluentIcons.arrow_download_20_regular,
                    onPressed: _installing
                        ? null
                        : () {
                            Navigator.of(context).pop();
                            widget.onInstallPlugin();
                          },
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        ActionButton.ghost(
          text: context.strings.common.close,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }

  static String _rangeText(ServiceRange? range) {
    if (range == null) return '';
    final max = range.max;
    return max == null ? '${range.min}+' : '${range.min}–$max';
  }

  Widget _detectionNote(BuildContext context, PluginServiceInfo info) {
    final t = context.strings.plugins;
    final detection = _detection;
    if (detection == null) {
      return Text(t.serviceChecking);
    }
    return switch (detection.status) {
      ServiceDetectionStatus.compatible => NoticeBanner(
          leading:
              const IconTile(icon: FluentIcons.checkmark_circle_24_regular),
          title: t.serviceDetectedCompatible(detection.version ?? ''),
        ),
      ServiceDetectionStatus.incompatible => NoticeBanner(
          kind: NoticeKind.warning,
          leading: const IconTile(
            icon: FluentIcons.warning_24_regular,
            tone: IconTileTone.error,
          ),
          title: t.serviceDetectedIncompatible(
            detection.version ?? '',
            _rangeText(info.current.range),
          ),
        ),
      ServiceDetectionStatus.unknown => NoticeBanner(
          leading: const IconTile(
            icon: FluentIcons.question_circle_24_regular,
            tone: IconTileTone.quiet,
          ),
          title: t.serviceNotDetected,
        ),
    };
  }

  List<Widget> _installers(BuildContext context, PluginServiceInfo info) {
    final t = context.strings.plugins;
    final os = Platform.operatingSystem;
    final file = PluginServiceInstaller.pick(info.current.installers, os);
    if (file == null || !_onDrive) {
      return [Text(t.serviceNotOnDrive)];
    }
    return [
      RowsCard(
        children: [
          AppRow(
            title: file.name,
            titleDirection: TextDirection.ltr,
            subtitle: [
              t.serviceCpu(file.arch),
              if (file.minOs.isNotEmpty) t.serviceMinOs(file.minOs),
              if (file.size > 0) formatBytes(file.size),
            ].join(' · '),
            trailing: ActionButton.recommended(
              text: t.serviceInstallerButton,
              icon: FluentIcons.arrow_download_20_regular,
              isLoading: _installing,
              onPressed: _installing ? null : () => _install(info),
            ),
          ),
        ],
      ),
    ];
  }
}
