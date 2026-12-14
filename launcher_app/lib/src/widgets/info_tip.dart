import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';

/// אייקון מידע קטן; ההסבר מופיע בריחוף בלבד, בלי טקסט קבוע במסך.
class InfoTip extends StatelessWidget {
  const InfoTip(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: message,
        waitDuration: const Duration(milliseconds: 300),
        child: Icon(
          FluentIcons.info_16_regular,
          size: 16,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      );
}
