import 'dart:async';

import 'package:flutter/material.dart';

import '../../controllers/defender_module_controller.dart';
import '../../controllers/stage_clock.dart';
import '../../l10n/app_strings_scope.dart';

/// הזמן הצפוי והזמן שחלף: המתקין של מיקרוסופט אינו מדווח התקדמות.
class DefenderApplyTime extends StatefulWidget {
  const DefenderApplyTime({super.key, required this.controller, this.style});

  final DefenderModuleController controller;
  final TextStyle? style;

  @override
  State<DefenderApplyTime> createState() => _DefenderApplyTimeState();
}

class _DefenderApplyTimeState extends State<DefenderApplyTime> {
  late final Timer _tick =
      Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));

  @override
  void initState() {
    super.initState();
    _tick;
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.strings.defender;
    final elapsed = widget.controller.applyElapsed();
    final full = widget.controller.applyIsFull;
    final late = elapsed > DefenderModuleController.usualApplyTime(full: full);
    return Text(
      '${t.applyElapsed(StageClock.format(elapsed))} · '
      '${late ? t.applySlow : t.applyExpected(full: full)}',
      style: widget.style,
    );
  }
}
