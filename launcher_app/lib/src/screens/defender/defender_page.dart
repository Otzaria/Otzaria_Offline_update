import 'dart:async';
import 'dart:io';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';

import '../../controllers/defender_module_controller.dart';
import '../../defender/defender_installer.dart';
import '../../defender/defender_scanner.dart';
import '../../services/byte_size.dart';
import '../../services/failure_text.dart';
import '../../services/timestamps.dart';
import '../../theme/theme_exports.dart';
import '../../widgets/screen_body.dart';
import '../../widgets/widgets_exports.dart';
import 'defender_apply_time.dart';

/// "עדכון Defender": החבילה שבכונן מול מה שמותקן, העדכון, סריקת הכונן
/// ומחיקת החבילות.
class DefenderPage extends StatefulWidget {
  const DefenderPage({
    super.key,
    required this.controller,
    required this.scanPath,
    this.readOnly = false,
    this.mirrorLocked = false,
    this.downloadPending = false,
    this.isWindows,
  });

  final DefenderModuleController controller;

  /// התיקייה של קובץ ההרצה; שורש הסריקה נגזר ממנה.
  final String scanPath;
  final bool readOnly;
  final bool mirrorLocked;

  /// ההורדה לכונן עוד כותבת (או תכתוב) את תיקיית החבילות.
  final bool downloadPending;

  /// `null` — לפי המערכת; בבדיקות נקבע במפורש.
  final bool? isWindows;

  @override
  State<DefenderPage> createState() => _DefenderPageState();
}

class _DefenderPageState extends State<DefenderPage> {
  DefenderApplyOutcome? _applyResult;
  DefenderScanOutcome? _scanResult;
  late final AppLifecycleListener _lifecycle;

  DefenderModuleController get _c => widget.controller;

  bool get _windows => widget.isWindows ?? Platform.isWindows;

  bool get _canWrite => !widget.readOnly && !widget.mirrorLocked;

  @override
  void initState() {
    super.initState();
    unawaited(_c.load());
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(_reread()));
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  /// Defender מתעדכן גם מחוץ לתוכנה, למשל בהרצה ידנית של החבילה.
  Future<void> _reread() async {
    if (_c.isApplying ||
        _c.isStartingService ||
        _c.isDownloading ||
        _c.isRemoving) {
      return;
    }
    await _c.load();
    if (!mounted || _c.driveIsNewer) return;
    if (_applyResult is DefenderUpdated) return;
    setState(() => _applyResult = null);
  }

  Future<void> _apply() async {
    setState(() {
      _applyResult = null;
      _scanResult = null;
    });
    final outcome = await _c.applyFromDrive();
    if (!mounted) return;
    setState(() => _applyResult = outcome);
  }

  Future<void> _startService() async {
    final t = context.strings.defender;
    final outcome = await _c.startService();
    if (!mounted) return;
    switch (outcome) {
      case DefenderServiceStarted():
        UiSnack.showSuccess(t.serviceStarted);
      case DefenderServiceDeclined():
        UiSnack.show(t.serviceStartDeclined);
      case DefenderServiceFailed(:final exitCode):
        UiSnack.showError(t.serviceStartFailed(exitCode));
    }
  }

  Future<void> _scan() async {
    setState(() {
      _applyResult = null;
      _scanResult = null;
    });
    final outcome = await _c.scan(
      DefenderModuleController.scanTargetFor(widget.scanPath),
    );
    if (!mounted) return;
    if (outcome is DefenderScanCancelled) {
      UiSnack.show(context.strings.defender.scanCancelled);
      return;
    }
    setState(() => _scanResult = outcome);
  }

  Future<void> _remove() async {
    final t = context.strings.defender;
    final approved = await showWarningDialog(
      context: context,
      title: t.removeConfirmTitle,
      content: t.removeConfirmContent,
      confirmText: t.removeConfirmButton,
    );
    if (!approved || !mounted) return;
    try {
      await _c.removeFromDrive();
      if (!mounted) return;
      setState(() => _applyResult = null);
      UiSnack.showSuccess(t.removeDone);
    } catch (e) {
      if (!mounted) return;
      UiSnack.showError(
        e is DefenderDriveBusy
            ? t.removeBlockedBusy
            : t.removeFailed(describeFailure(e)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.strings.defender;
    return ListenableBuilder(
      listenable: _c,
      builder: (context, _) => ScreenBody(
        title: t.pageTitle,
        description: t.pageDescription,
        children: [
          if (!_windows)
            EmptyState(
              key: const ValueKey('defender.windowsOnly'),
              icon: FluentIcons.shield_24_regular,
              title: t.windowsOnlyTitle,
              body: t.windowsOnlyBody,
              quiet: true,
            )
          else ...[
            ..._drive(context),
            ..._applySection(context),
            ..._scanSection(context),
          ],
          if (_c.hasAnyPackage) ..._removeSection(context),
        ],
      ),
    );
  }

  // ── הכונן והמחשב הזה ──────────────────────────────────────────────────────

  List<Widget> _drive(BuildContext context) {
    final t = context.strings.defender;
    final package = _c.packageForThisMachine;
    if (package == null) {
      final noArch = _c.hasAnyPackage;
      return [
        SectionLabel(t.driveSection, first: true),
        EmptyState(
          key: const ValueKey('defender.empty'),
          icon: FluentIcons.shield_dismiss_24_regular,
          title: noArch
              ? t.emptyArchTitle(_c.thisMachineArch.fwlinkArch)
              : t.emptyTitle,
          body: noArch ? t.emptyArchBody : t.emptyBody,
          quiet: true,
        ),
      ];
    }
    final installed = _c.installedVersion;
    final applied = _c.machineState?.appliedAt;
    final days = _c.daysSinceApplied();
    return [
      SectionLabel(t.driveSection, first: true),
      RowsCard(
        children: [
          AppRow(
            key: const ValueKey('defender.drive'),
            leading: const IconTile(
              icon: FluentIcons.usb_stick_24_regular,
              size: IconTileSize.sm,
              tone: IconTileTone.quiet,
            ),
            title: t.driveVersion(package.version),
            subtitle: t.driveDetails(
              formatStoreLocalDate(package.downloadedAt),
              formatBytes(package.sizeBytes),
            ),
          ),
          if (package.delta case final delta?)
            AppRow(
              key: const ValueKey('defender.delta'),
              leading: const IconTile(
                icon: FluentIcons.arrow_download_24_regular,
                size: IconTileSize.sm,
                tone: IconTileTone.quiet,
              ),
              title: t.driveDeltaTitle(delta.version),
              subtitle: t.driveDeltaDetails(
                formatStoreLocalDate(delta.downloadedAt),
                formatBytes(delta.sizeBytes),
              ),
            ),
        ],
      ),
      if (package.deltaFrozen)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            t.deltaFrozenNote,
            key: const ValueKey('defender.frozen'),
            style: AppTextStyles.rowSub.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      SectionLabel(t.thisComputerSection),
      RowsCard(
        children: [
          AppRow(
            key: const ValueKey('defender.installed'),
            leading: const IconTile(
              icon: FluentIcons.desktop_24_regular,
              size: IconTileSize.sm,
              tone: IconTileTone.quiet,
            ),
            title: installed == null
                ? t.installedUnknown
                : t.installedVersionTitle(installed),
            subtitle: installed == null || applied == null || days == null
                ? null
                : days <= 0
                    ? t.installedAppliedToday
                    : t.installedApplied(formatStoreLocalDate(applied), days),
            trailing: _c.serviceStopped
                ? StatusChip(
                    kind: StatusKind.error,
                    label: t.serviceStoppedChip,
                  )
                : installed != null && !_c.driveIsNewer
                    ? StatusChip(kind: StatusKind.ok, label: t.upToDate)
                    : null,
          ),
        ],
      ),
    ];
  }

  // ── עדכון ─────────────────────────────────────────────────────────────────

  List<Widget> _applySection(BuildContext context) {
    final t = context.strings.defender;
    if (_c.packageForThisMachine == null) return const [];
    final enabled = _c.driveIsNewer &&
        !_c.serviceStopped &&
        !_c.isStartingService &&
        !_c.isApplying &&
        !_c.isScanning &&
        !widget.downloadPending;
    return [
      SectionLabel(t.applySection),
      if (_c.clockIsBehind())
        NoticeBanner(
          key: const ValueKey('defender.clock'),
          leading: const IconTile(
            icon: FluentIcons.clock_24_regular,
            tone: IconTileTone.quiet,
          ),
          title: t.clockBehindTitle,
          body: t.clockBehindBody,
          kind: NoticeKind.notice,
        ),
      if (_c.serviceStopped) _serviceBanner(context),
      if (_applyResult != null) _applyBanner(context, _applyResult!),
      AppCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _c.driveIsNewer ? t.applyBody : t.applyNotNeeded,
              style: AppTextStyles.rowSub.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            if (_planHeader(context) case final header?) ...[
              header,
              const SizedBox(height: 8),
            ],
            if (_applySteps(context) case final steps
                when steps.isNotEmpty) ...[
              _stepList(steps),
              const SizedBox(height: 12),
            ],
            if (_c.isApplying) ...[
              Text(
                t.applyRunning,
                style: AppTextStyles.rowSub.copyWith(
                  color: Theme.of(context).colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              DefenderApplyTime(
                key: const ValueKey('defender.apply.time'),
                controller: _c,
                style: AppTextStyles.rowTitle.copyWith(
                  color: Theme.of(context).colorScheme.onSurface,
                ),
              ),
            ] else
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: ActionButton.recommended(
                  key: const ValueKey('defender.apply'),
                  text: t.applyButton,
                  icon: FluentIcons.shield_checkmark_24_regular,
                  onPressed: enabled ? () => unawaited(_apply()) : null,
                ),
              ),
          ],
        ),
      ),
    ];
  }

  Widget _serviceBanner(BuildContext context) {
    final t = context.strings.defender;
    return NoticeBanner(
      key: const ValueKey('defender.service.stopped'),
      leading: const IconTile(
        icon: FluentIcons.shield_error_24_regular,
        tone: IconTileTone.error,
      ),
      title: t.serviceStoppedTitle,
      body: t.serviceStoppedBody,
      kind: NoticeKind.warning,
      actions: [
        ActionButton.neutral(
          key: const ValueKey('defender.service.start'),
          text: _c.isStartingService ? t.serviceStarting : t.serviceStartButton,
          icon: FluentIcons.play_24_regular,
          onPressed: _c.isStartingService || _c.isApplying
              ? null
              : () => unawaited(_startService()),
        ),
      ],
    );
  }

  /// כותרת התוכנית, והסבר קצר למה שני שלבים; רק לפני ההרצה.
  Widget? _planHeader(BuildContext context) {
    final t = context.strings.defender;
    final plan = _c.applyPlan;
    if (_c.isApplying || plan == null || plan.isCurrent) return null;
    if (_applyResult is DefenderUpdated) return null;
    final style = AppTextStyles.rowSub.copyWith(
      color: Theme.of(context).colorScheme.onSurface,
    );
    return Column(
      key: const ValueKey('defender.apply.plan'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          plan.steps.length == 1 ? t.planOneStep : t.planTwoSteps,
          style: style,
        ),
        if (plan.steps.length > 1) ...[
          const SizedBox(height: 4),
          Text(t.planWhyTwo, style: style),
        ],
        const SizedBox(height: 4),
        Text(t.applyExpected(full: plan.needsFull), style: style),
        if (plan.fallback != null) ...[
          const SizedBox(height: 4),
          Text(
            t.planFallbackNote,
            key: const ValueKey('defender.apply.fallback'),
            style: style,
          ),
        ],
      ],
    );
  }

  _Step _stepOf(
    BuildContext context,
    DefenderPlanStep step,
    StageState state, {
    bool? applied,
  }) {
    final t = context.strings.defender;
    final full = step.kind == DefenderStepKind.full;
    return _Step(
      full ? t.stepFullTitle : t.stepDeltaTitle,
      state,
      detail: applied == null
          ? (full
              ? t.stepFullDetail(formatBytes(step.sizeBytes))
              : t.stepDeltaDetail(step.version))
          : (applied ? t.stepApplied : t.stepNotApplied),
      failed: applied == false,
    );
  }

  /// רשימת שלבים ולא פס יחיד: ריצה אחת כוללת כמה חבילות ברצף.
  List<_Step> _applySteps(BuildContext context) {
    final plan = _c.applyPlan;
    if (_c.isApplying) {
      return [
        for (final step in plan?.steps ?? const <DefenderPlanStep>[])
          _stepOf(context, step, StageState.current),
      ];
    }
    List<_Step> rows(List<DefenderStepResult> list) => [
          for (final r in list)
            _stepOf(
              context,
              r.step,
              StageState.done,
              applied: r.applied,
            ),
        ];
    return switch (_applyResult) {
      DefenderUpdated(:final results) => rows(results),
      DefenderApplyFailed(results: final r) when r.isNotEmpty => rows(r),
      _ => [
          for (final step in plan?.steps ?? const <DefenderPlanStep>[])
            _stepOf(context, step, StageState.waiting),
        ],
    };
  }

  Widget _stepList(List<_Step> steps) => Builder(
        builder: (context) => _stepColumn(context, steps),
      );

  Widget _stepColumn(BuildContext context, List<_Step> steps) => Column(
        key: const ValueKey('defender.apply.steps'),
        children: [
          for (final step in steps)
            StageRow(
              icon: FluentIcons.shield_checkmark_24_regular,
              title: step.title,
              detail: step.detail,
              state: step.state,
              mark: step.failed
                  ? Icon(
                      FluentIcons.error_circle_24_filled,
                      size: 22,
                      color: Theme.of(context).colorScheme.error,
                    )
                  : null,
              extra: step.state == StageState.current
                  ? const Padding(
                      padding: EdgeInsets.only(top: 8),
                      child: AppProgressBar(thin: true),
                    )
                  : null,
            ),
        ],
      );

  Widget _applyBanner(BuildContext context, DefenderApplyOutcome outcome) {
    final t = context.strings.defender;
    const warn = IconTile(
      icon: FluentIcons.error_circle_24_regular,
      tone: IconTileTone.error,
    );
    const done = IconTile(icon: FluentIcons.checkmark_circle_24_regular);
    const info = IconTile(icon: FluentIcons.info_24_regular);
    Widget detail(String message) => Text(
          message,
          style: AppTextStyles.rowSub.copyWith(
            color: Theme.of(context).colorScheme.onSurface,
          ),
        );
    return switch (outcome) {
      DefenderUpdated(:final version) => NoticeBanner(
          key: const ValueKey('defender.apply.updated'),
          leading: done,
          title: t.applyUpdated(version),
          body: t.applyThenScan,
          actions: [
            ActionButton.neutral(
              key: const ValueKey('defender.apply.scanAfter'),
              text: t.scanButton,
              icon: FluentIcons.search_24_regular,
              onPressed: _c.isScanning ? null : () => unawaited(_scan()),
            ),
          ],
        ),
      DefenderAlreadyCurrent(:final installedVersion) => NoticeBanner(
          key: const ValueKey('defender.apply.current'),
          leading: done,
          title: t.applyAlreadyCurrent(installedVersion),
        ),
      DefenderDeclined() => NoticeBanner(
          key: const ValueKey('defender.apply.declined'),
          leading: info,
          title: t.applyDeclined,
        ),
      DefenderSignatureInvalid(:final message, inconclusive: true) =>
        NoticeBanner(
          key: const ValueKey('defender.apply.inconclusive'),
          leading: warn,
          title: t.inconclusiveTitle,
          body: t.inconclusiveBody,
          below: detail(message),
          kind: NoticeKind.warning,
        ),
      DefenderDamaged(:final message) ||
      DefenderSignatureInvalid(:final message) =>
        NoticeBanner(
          key: const ValueKey('defender.apply.tamper'),
          leading: warn,
          title: t.tamperTitle,
          body: t.tamperBody,
          below: detail(message),
          kind: NoticeKind.warning,
        ),
      DefenderApplyFailed(:final message) => NoticeBanner(
          key: const ValueKey('defender.apply.failed'),
          leading: warn,
          title: t.applyFailedTitle,
          body: message,
          kind: NoticeKind.warning,
        ),
    };
  }

  // ── סריקה ─────────────────────────────────────────────────────────────────

  List<Widget> _scanSection(BuildContext context) {
    final t = context.strings.defender;
    final target = DefenderModuleController.scanTargetFor(widget.scanPath);
    return [
      SectionLabel(t.scanSection),
      if (_scanResult != null) _scanBanner(context, _scanResult!),
      AppCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              t.scanBody,
              style: AppTextStyles.rowSub.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Text(
                  t.scanTarget,
                  style: AppTextStyles.rowSub.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: PathText(target, key: const ValueKey('defender.path')),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (_c.isScanning)
              Row(
                children: [
                  Expanded(child: _progress(context, t.scanRunning)),
                  const SizedBox(width: 12),
                  ActionButton.neutral(
                    key: const ValueKey('defender.scan.cancel'),
                    text: t.scanCancelButton,
                    onPressed: _c.cancelScan,
                  ),
                ],
              )
            else
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: ActionButton.neutral(
                  key: const ValueKey('defender.scan'),
                  text: t.scanButton,
                  icon: FluentIcons.search_24_regular,
                  onPressed: _c.isApplying ? null : () => unawaited(_scan()),
                ),
              ),
          ],
        ),
      ),
    ];
  }

  Widget _scanBanner(BuildContext context, DefenderScanOutcome outcome) {
    final t = context.strings.defender;
    const warn = IconTile(
      icon: FluentIcons.error_circle_24_regular,
      tone: IconTileTone.error,
    );
    return switch (outcome) {
      DefenderScanClean() => NoticeBanner(
          key: const ValueKey('defender.scan.clean'),
          leading:
              const IconTile(icon: FluentIcons.checkmark_circle_24_regular),
          title: t.scanClean,
        ),
      DefenderScanThreats(:final details) => NoticeBanner(
          key: const ValueKey('defender.scan.threats'),
          leading: warn,
          title: t.scanThreatsTitle,
          body: t.scanThreatsBody,
          kind: NoticeKind.warning,
          below: SelectableText(
            details,
            textDirection: TextDirection.ltr,
            style: AppTextStyles.meta.copyWith(
              fontFamily: 'Consolas',
              fontFamilyFallback: const ['Cascadia Mono', 'monospace'],
              color: Theme.of(context).colorScheme.onSurface,
            ),
          ),
        ),
      DefenderScanUnavailable() => NoticeBanner(
          key: const ValueKey('defender.scan.unavailable'),
          leading: const IconTile(icon: FluentIcons.info_24_regular),
          title: t.scanUnavailable,
        ),
      DefenderScanFailed(:final message) => NoticeBanner(
          key: const ValueKey('defender.scan.failed'),
          leading: warn,
          title: t.scanFailedTitle,
          body: message,
          kind: NoticeKind.warning,
        ),
      DefenderScanCancelled() => const SizedBox.shrink(),
    };
  }

  // ── ניהול החבילות ─────────────────────────────────────────────────────────

  List<Widget> _removeSection(BuildContext context) {
    final t = context.strings.defender;
    return [
      SectionLabel(t.removeSection),
      AppCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _canWrite ? t.removeBody : t.removeReadOnly,
              style: AppTextStyles.rowSub.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: ActionButton.warning(
                key: const ValueKey('defender.remove'),
                text: t.removeButton,
                icon: FluentIcons.delete_24_regular,
                onPressed: _canWrite &&
                        !_c.isApplying &&
                        !_c.isRemoving &&
                        !_c.isDownloading &&
                        !widget.downloadPending
                    ? () => unawaited(_remove())
                    : null,
              ),
            ),
          ],
        ),
      ),
    ];
  }

  Widget _progress(BuildContext context, String label) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: AppTextStyles.rowSub.copyWith(
              color: Theme.of(context).colorScheme.onSurface,
            ),
          ),
          const SizedBox(height: 8),
          const AppProgressBar(),
        ],
      );
}

class _Step {
  const _Step(this.title, this.state, {this.detail, this.failed = false});

  final String title;
  final StageState state;
  final String? detail;
  final bool failed;
}
