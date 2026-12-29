import 'dart:async';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';

import '../../controllers/defender_module_controller.dart';
import '../../defender/defender_installer.dart';
import '../../theme/theme_exports.dart';
import '../../widgets/widgets_exports.dart';
import 'defender_apply_time.dart';

/// עדכון Defender לצד "עדכון כאן": מסך המשימה מכסה את הדף של Defender.
class DefenderTaskCard extends StatelessWidget {
  const DefenderTaskCard({
    super.key,
    required this.controller,
    this.downloadPending = false,
  });

  final DefenderModuleController controller;

  /// ראו `DefenderPage.downloadPending`.
  final bool downloadPending;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final row = _row(context);
          return row == null
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: RowsCard(children: [row]),
                );
        },
      );

  Widget? _row(BuildContext context) {
    final c = controller;
    final t = context.strings.defender;
    if (c.isApplying) {
      return StageRow(
        key: const ValueKey('defender.task.running'),
        icon: FluentIcons.shield_checkmark_24_regular,
        title: t.pageTitle,
        detail: t.applyRunning,
        state: StageState.current,
        extra: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 8),
            const AppProgressBar(thin: true),
            const SizedBox(height: 4),
            DefenderApplyTime(
              controller: c,
              style: AppTextStyles.meta.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }
    final last = c.lastApply;
    if (last is DefenderUpdated && !c.driveIsNewer) {
      return StageRow(
        key: const ValueKey('defender.task.done'),
        icon: FluentIcons.shield_checkmark_24_regular,
        title: t.pageTitle,
        detail: t.applyUpdated(last.version),
        state: StageState.done,
      );
    }
    final failed = switch (last) {
      DefenderDamaged() ||
      DefenderSignatureInvalid() ||
      DefenderApplyFailed() =>
        true,
      _ => false,
    };
    final enabled = c.canApply && !downloadPending;
    // כשל נאמר גם כשאי אפשר לנסות שוב מכאן, למשל כששירות Defender עצור.
    if (!enabled && !(failed && c.driveIsNewer)) return null;
    return AppRow(
      key: const ValueKey('defender.task.offer'),
      leading: const IconTile(
        icon: FluentIcons.shield_checkmark_24_regular,
        size: IconTileSize.sm,
      ),
      title: t.pageTitle,
      subtitle: failed
          ? t.taskFailed
          : last is DefenderDeclined
              ? t.applyDeclined
              : t.taskOffer,
      trailing: enabled
          ? ActionButton.neutral(
              key: const ValueKey('defender.task.apply'),
              text: t.applyButton,
              size: ActionButtonSize.sm,
              onPressed: () => unawaited(c.applyFromDrive()),
            )
          : null,
    );
  }
}
