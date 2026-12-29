import 'dart:io';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';

import '../theme/theme_exports.dart';
import '../widgets/widgets_exports.dart';
import 'tasks/task_parts.dart';

/// העלייה נכשלה לפני שנבנה ממשק. בלי המסך הזה נשאר ה-splash, או כלום.
class StartupFailureScreen extends StatelessWidget {
  const StartupFailureScreen({
    super.key,
    required this.error,
    required this.logPath,
    this.showWindowButtons,
    this.onClose,
  });

  final Object error;

  /// `null` כשלא הצלחנו לכתוב את הלוג בשום מקום.
  final String? logPath;

  final bool? showWindowButtons;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = context.strings.startupFailure;
    final path = logPath;

    return Scaffold(
      backgroundColor: AppSurfaces.panelBackground(context),
      body: Column(
        children: [
          AppTitleBar(showTitle: false, showWindowButtons: showWindowButtons),
          Expanded(
            child: TaskResult(
              badge: const ResultBadge(
                kind: ResultBadgeKind.error,
                icon: FluentIcons.warning_24_regular,
              ),
              title: t.title,
              body: t.explanation,
              extra: [
                const SizedBox(height: 16),
                InfoErrorRow(message: '$error'),
                if (path != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    t.logFileTitle,
                    style: AppTextStyles.meta.copyWith(color: cs.onSurface),
                  ),
                  const SizedBox(height: 4),
                  PathText(path),
                ],
              ],
              actions: [
                if (path != null)
                  ActionButton.recommended(
                    text: context.strings.common.copyPathButton,
                    icon: FluentIcons.copy_24_regular,
                    size: ActionButtonSize.lg,
                    expand: true,
                    autofocus: true,
                    onPressed: () => copyPath(path),
                  ),
                ActionButton.neutral(
                  text: t.closeButton,
                  icon: FluentIcons.dismiss_24_regular,
                  size: ActionButtonSize.lg,
                  expand: true,
                  onPressed: onClose ?? () => exit(1),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
