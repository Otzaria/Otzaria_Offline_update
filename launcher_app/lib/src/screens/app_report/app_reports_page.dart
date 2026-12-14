import 'package:flutter/material.dart';

import '../../controllers/app_reports_controller.dart';
import '../../l10n/app_strings_scope.dart';
import '../../widgets/screen_body.dart';
import 'app_reports_panel.dart';

/// ניהול הדיווחים על הכלי (`AppReportsRoute`): תור, היסטוריה ומחיקה. תחת
/// ההגדרות, ולכן מאחורי סיסמת מצב הסייפר.
class AppReportsPage extends StatelessWidget {
  const AppReportsPage({super.key, required this.reports, this.connection});

  final AppReportsController reports;

  /// שליחה רק כשידוע שיש חיבור.
  final bool? connection;

  @override
  Widget build(BuildContext context) {
    return ScreenBody(
      title: context.strings.appReports.manageTileTitle,
      children: [AppReportsPanel(reports: reports, connection: connection)],
    );
  }
}
