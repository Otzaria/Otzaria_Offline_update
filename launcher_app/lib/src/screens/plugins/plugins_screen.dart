import 'dart:async';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:plugins_manager/plugins_manager.dart';

import '../../controllers/app_reports_controller.dart';
import '../../controllers/error_reports_controller.dart';
import '../../controllers/plugins_module_controller.dart';
import '../../services/drive_mode.dart';
import '../../services/failure_text.dart';
import '../../services/native_file_dialogs.dart';
import '../../services/timestamps.dart';
import '../../shell/shell_keys.dart';
import '../../theme/theme_exports.dart';
import '../../widgets/widgets_exports.dart';
import '../store_kit/store_kit.dart';
import 'plugin_detail_view.dart';
import 'plugin_filters_bar.dart';
import 'plugin_report_dialog.dart';
import 'plugin_selection_bar.dart';
import 'plugin_store_card.dart';
import 'plugin_visuals.dart';
import 'store_app_export_flow.dart';

/// חנות התוספים בסגנון האתר. הכול נטען מהכונן; "רענון" הוא הפעולה
/// היחידה שפונה לאתר, ותמיד בלחיצה.
class PluginsScreen extends StatefulWidget {
  const PluginsScreen({
    super.key,
    required this.controller,
    this.active = true,
    this.readOnly = false,
    this.driveFull = false,
    this.mirrorLocked = false,
    this.busyElsewhere = false,
    this.syncBlockedElsewhere = false,
    this.online,
    this.otzariaInstalled = true,
    this.detailId,
    this.onDetailChanged,
    this.onOpenHelp,
    this.reports,
    this.appReports,
  });

  final PluginsModuleController controller;
  final ErrorReportsController? reports;

  /// הכתובת השמורה לדיווחים, משותפת לדיווח על תוסף.
  final AppReportsController? appReports;

  /// המקטע נשאר בנוי גם כשהבית או משימה מסתירים אותו.
  final bool active;
  final bool readOnly;
  final bool driveFull;
  final bool mirrorLocked;

  /// התקנה, שמירה וייצוא — מראה התוספים נכתבת, או שאוצריא מוחלפת עכשיו.
  final bool busyElsewhere;

  /// "רענון" — מישהו אחר קורא או כותב עכשיו את מראה התוספים.
  final bool syncBlockedElsewhere;

  /// `false` — אין אינטרנט במחשב הזה, ו"רענון" אינו מוצג.
  final bool? online;

  /// בלי אוצריא אין למי למסור תוסף.
  final bool otzariaInstalled;

  /// עם [onDetailChanged] — התוסף שפרטיו מוצגים הוא נתיב בנווט, כך שחזרה
  /// ו-Esc מהפרטים מובילים לרשימה. בלעדיו המסך זוכר בעצמו.
  final String? detailId;
  final ValueChanged<String?>? onDetailChanged;

  /// "איך זה עובד?" במצב הריק כשאין אינטרנט.
  final VoidCallback? onOpenHelp;

  @override
  State<PluginsScreen> createState() => _PluginsScreenState();
}

class _PluginsScreenState extends State<PluginsScreen> {
  final TextEditingController _search = TextEditingController();

  String? _localSelectedId;

  String? get _selectedId =>
      widget.onDetailChanged == null ? _localSelectedId : widget.detailId;

  void _select(String? id) {
    final external = widget.onDetailChanged;
    if (external != null) {
      external(id);
    } else {
      setState(() => _localSelectedId = id);
    }
  }

  bool _stopSync = false;

  PluginsModuleController get _c => widget.controller;

  @override
  void initState() {
    super.initState();
    _search.text = _c.search;
    _c.addListener(_onControllerChange);
    _captureNew();
  }

  @override
  void didUpdateWidget(covariant PluginsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.active && widget.active) _captureNew();
  }

  @override
  void dispose() {
    _c.removeListener(_onControllerChange);
    _search.dispose();
    super.dispose();
  }

  void _onControllerChange() {
    if (!mounted) return;
    if (_search.text != _c.search) _search.text = _c.search;
    setState(() {});
    _captureNew();
  }

  /// מה שחדש — גם מה שהגיע בסנכרון שרץ עכשיו — מסומן בשבב ונרשם כ"נראה".
  void _captureNew() {
    if (!widget.active || _c.status != PluginsModuleStatus.ready) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !widget.active ||
          _c.status != PluginsModuleStatus.ready) {
        return;
      }
      final fresh = _c.newPlugins;
      if (fresh.isEmpty) return;
      unawaited(_c.markNewSeen(fresh));
      setState(() {});
    });
  }

  bool get _canSync => !widget.readOnly && widget.online != false;

  // ── פעולות ────────────────────────────────────────────────────────────────

  Future<void> _sync() async {
    if (widget.readOnly) {
      final t = context.strings.readOnlyDrive;
      UiSnack.show(widget.mirrorLocked
          ? t.downloadsDisabledSnackMirrorLocked
          : widget.driveFull
              ? t.downloadsDisabledSnackDriveFull
              : t.downloadsDisabledSnack);
      return;
    }
    final t = context.strings.plugins;
    _stopSync = false;
    if (!await _c.sync(isCancelled: () => _stopSync)) {
      final reason = _c.syncBlockedReason();
      if (reason != null && mounted) UiSnack.show(reason);
      return;
    }
    if (!mounted) return;
    final warnings = _c.syncWarnings;
    final shabbat = _c.shabbatNotice;
    if (_c.storageFailure case final full?) {
      UiSnack.showError('$full');
    } else if (_c.lastSyncOutcome?.cancelled ?? false) {
      UiSnack.show(t.syncStoppedSnack);
    } else if (shabbat != null) {
      UiSnack.show(shabbat);
    } else if (_c.status == PluginsModuleStatus.error) {
      UiSnack.showError(_c.errorMessage ?? t.syncFailedSnack);
    } else if (warnings.isNotEmpty) {
      // בלי ההודעה הזו סנכרון שבו קבצים לא ירדו נראה כהצלחה מלאה.
      UiSnack.showError(t.syncDoneWithWarningsSnack(warnings.length));
    } else {
      UiSnack.showSuccess(
        t.syncDoneSnack(_c.lastSyncOutcome?.fetched ?? 0, _c.plugins.length),
      );
    }
  }

  Future<void> _save(StorePlugin plugin) async {
    final t = context.strings.plugins;
    final destPath = await NativeFileDialogs.saveFile(
      dialogTitle: t.saveDialogTitle,
      fileName: _c.suggestedFileName(plugin),
      allowedExtensions: const ['otzplugin'],
    );
    if (destPath == null || !mounted) return;

    final result = await _c.saveCopy(plugin, destPath);
    if (!mounted) return;
    if (result.success) {
      UiSnack.showSuccess(t.saveDoneSnack);
    } else {
      UiSnack.showError(result.error ?? t.saveFailedSnack);
    }
  }

  Future<void> _install(StorePlugin plugin, {String? version}) async {
    final t = context.strings.plugins;
    final result = await _c.deliver(plugin, version: version);
    if (result.success) {
      UiSnack.show(t.installSentSnack(plugin.name));
    } else {
      UiSnack.showError(result.error ?? t.installFailedSnack);
    }
  }

  /// "עדכון הכול": אחד אחרי השני, במרווח — ראו `deliverUpdates`. הודעה אחת
  /// בסוף: הודעה לכל כישלון הייתה נדרסת מיד בהודעה שאחריה.
  Future<void> _updateAll() async {
    final t = context.strings.plugins;
    final targets =
        _pendingUpdates.where(_c.canDirectInstall).toList(growable: false);
    final outcome = await _c.updateAll(targets);
    if (outcome == null) return;
    final sent = outcome.sent.length;
    if (outcome.failed.isNotEmpty) {
      final names =
          t.joinNames([for (final f in outcome.failed) f.plugin.name]);
      final failure = sent == 0
          ? t.updateAllNoneSentSnack(names)
          : t.updateAllPartlySentSnack(sent, names);
      final errors = {for (final failed in outcome.failed) failed.error};
      final detail = errors.length == 1 ? errors.single : null;
      final message = detail == null ? failure : '$failure\n$detail';
      UiSnack.showError(
        outcome.stopped ? '${t.updateAllStoppedPrefix} $message' : message,
      );
    } else if (sent > 0) {
      UiSnack.show(outcome.stopped
          ? t.updateAllStoppedSnack(sent)
          : t.updatesSentSnack(sent));
    } else if (outcome.stopped) {
      UiSnack.show(t.updateAllStoppedNoneSnack);
    }
  }

  /// המסומנים שאפשר לשלוח לאוצריא עכשיו.
  List<StorePlugin> get _installTargets => [
        for (final plugin in _c.selectedPlugins)
          if (_isInstallable(plugin)) plugin,
      ];

  bool _isInstallable(StorePlugin plugin) {
    final state = pluginCardStateOf(
      _c,
      plugin,
      busy: _c.isDelivering(plugin),
      otzariaInstalled: widget.otzariaInstalled,
      online: widget.online,
    );
    return state == PluginCardState.install || state == PluginCardState.update;
  }

  /// "התקנת כל המסומנים": אותה שליחה במרווח של "עדכון הכול".
  Future<void> _installSelected() async {
    final t = context.strings.plugins;
    final outcome = await _c.updateAll(_installTargets);
    if (outcome == null) return;
    final sent = outcome.sent.length;
    if (outcome.failed.isNotEmpty) {
      final names =
          t.joinNames([for (final f in outcome.failed) f.plugin.name]);
      final failure = sent == 0
          ? t.updateAllNoneSentSnack(names)
          : t.installSelectedPartlySentSnack(sent, names);
      final errors = {for (final failed in outcome.failed) failed.error};
      final detail = errors.length == 1 ? errors.single : null;
      final message = detail == null ? failure : '$failure\n$detail';
      UiSnack.showError(
        outcome.stopped
            ? '${t.installSelectedStoppedPrefix} $message'
            : message,
      );
    } else if (sent > 0) {
      UiSnack.show(outcome.stopped
          ? t.installSelectedStoppedSnack(sent)
          : t.installSelectedSentSnack(sent));
    } else if (outcome.stopped) {
      UiSnack.show(t.installSelectedStoppedNoneSnack);
    }
  }

  Future<void> _saveGroup() async {
    final name = await showSaveGroupDialog(context);
    if (name == null || !mounted) return;
    try {
      if (await _c.saveSelectionAsGroup(name) && mounted) {
        UiSnack.showSuccess(context.strings.plugins.groupSavedSnack(name));
      }
    } catch (error) {
      if (mounted) UiSnack.showError(describeFailure(error));
    }
  }

  /// למה פעולות התוספים מושבתות עכשיו, או `null`. הסנכרון מחליף קבצים
  /// במראה, והמסירה והשמירה קוראות מאותה מראה.
  String? _blockedReason(BuildContext context) {
    final t = context.strings.plugins;
    if (_c.isSyncing) return t.actionsBlockedSyncing;
    if (_c.isExporting) return t.actionsBlockedExporting;
    if (_c.isUpdatingAll) return t.actionsBlockedUpdatingAll;
    if (_c.isDeliveryRunActive) return t.actionsBlockedDelivering;
    // הורדה, החלת ספרייה או התקנת אוצריא — המראה עשויה להתחלף באמצע.
    if (widget.busyElsewhere) return t.actionsBlockedElsewhere;
    return null;
  }

  /// עדכונים שעוד לא נשלחו לאוצריא, בלשונית הפתוחה.
  List<StorePlugin> get _pendingUpdates => [
        for (final plugin in _c.sectionUpdates)
          if (!_c.isAwaitingInstallOf(plugin)) plugin,
      ];

  void _clearFilters() {
    _search.clear();
    _c.clearFilters();
  }

  // ── תצוגה ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final id = _selectedId;
    final selected = id == null ? null : _c.byId(id);
    if (selected != null) {
      return PluginDetailView(
        plugin: selected,
        controller: _c,
        busy: _c.isDelivering(selected),
        blockedReason: _blockedReason(context),
        otzariaInstalled: widget.otzariaInstalled,
        online: widget.online,
        onSave: () => _save(selected),
        onInstall: () => _install(selected),
        onInstallVersion: (version) => _install(selected, version: version),
        onReport: reportsBlockedFor(
                  readOnly: widget.readOnly,
                  mirrorLocked: widget.mirrorLocked,
                ) ||
                widget.reports == null
            ? null
            : () => showPluginReportDialog(context,
                plugin: selected,
                reports: widget.reports!,
                initialEmail: widget.appReports?.savedEmail ?? '',
                saveEmail: widget.appReports?.saveEmail),
        onTagSelected: (tag) {
          _clearFilters();
          _c.setTagFilter(tag);
          _select(null);
        },
        onCategorySelected: (slug) {
          _clearFilters();
          _c.setCategory(slug);
          _select(null);
        },
      );
    }
    return StoreBody(slivers: _slivers(context));
  }

  List<Widget> _slivers(BuildContext context) {
    final t = context.strings.plugins;
    final lastSync = _c.lastSync;
    final ready = _c.status == PluginsModuleStatus.ready;
    final empty = _c.plugins.isEmpty;
    final busy = _c.isSyncing ||
        _c.isReadingMirror ||
        _c.isExporting ||
        _c.isUpdatingAll ||
        widget.syncBlockedElsewhere;
    final blockedReason = _blockedReason(context);
    final failed = _c.errorMessage != null;

    return [
      StoreBody.block(
        StorePageHead(
          title: t.storeTitle,
          description: lastSync == null
              ? t.storeSubtitle
              : '${t.storeSubtitle} ${t.asOfDate(formatStoreLocalDate(lastSync))}',
          actions: [
            // בחנות ריקה "רענון" הוא הפעולה הראשית של המצב הריק.
            if (_canSync && !empty)
              ActionButton.ghost(
                text: t.refreshButton,
                icon: FluentIcons.arrow_sync_20_regular,
                spinning: _c.isSyncing,
                onPressed: busy ? null : () => unawaited(_sync()),
              ),
          ],
        ),
      ),
      if (ready && _c.hiddenByFilter > 0)
        StoreBody.block(
          StoreNote(
            context.strings.pluginFilter.storeHiddenNotice(_c.hiddenByFilter),
            key: const ValueKey('store.hiddenByFilter'),
          ),
          bottom: 10,
        ),
      if (_c.isSyncing) StoreBody.block(_syncProgress(context), bottom: 14),
      if (failed)
        StoreBody.block(
          AppCard(
            padding: const EdgeInsets.all(16),
            child: InfoErrorRow(message: _c.errorMessage!, onRetry: _c.load),
          ),
          bottom: 14,
        ),
      if (_c.status == PluginsModuleStatus.loading)
        StoreBody.block(
          AppCard(
            padding: const EdgeInsets.all(16),
            child: InfoProgressRow(stage: t.loadingCatalog),
          ),
        )
      // אחרי כשל טעינה הרשימה ריקה כי לא נקראה — לא כי אין תוספים.
      // כשהכול סונן, ההודעה שלמעלה היא ההסבר — לא "החנות ריקה".
      else if (empty && _c.hiddenByFilter == 0 && !_c.isSyncing && !failed)
        StoreBody.block(
          EmptyState(
            icon: FluentIcons.puzzle_piece_24_regular,
            title: t.emptyTitle,
            body: _canSync ? t.emptyBodyOnline : t.emptyBodyOffline,
            actions: [
              if (_canSync)
                ActionButton.recommended(
                  text: t.refreshButton,
                  icon: FluentIcons.arrow_sync_20_regular,
                  onPressed: busy ? null : () => unawaited(_sync()),
                )
              else ...[
                ActionButton.neutral(
                  key: ShellKeys.storeEmptyReload,
                  text: t.reloadButton,
                  icon: FluentIcons.arrow_clockwise_20_regular,
                  onPressed: busy || widget.busyElsewhere ? null : _c.load,
                ),
                if (widget.onOpenHelp case final help?)
                  ActionButton.ghost(
                    text: t.howItWorksButton,
                    icon: FluentIcons.question_circle_20_regular,
                    onPressed: help,
                  ),
              ],
            ],
          ),
        )
      else if (!empty) ...[
        if (_c.hasSections) StoreBody.block(_sections(context), bottom: 12),
        StoreBody.block(
          PluginFiltersBar(controller: _c, searchController: _search),
          bottom: 6,
        ),
        if ((ready || _c.isUpdatingAll) &&
            (_c.selectedCount > 0 || _c.groups.isNotEmpty))
          StoreBody.block(_selectionBar(blocked: blockedReason != null)),
        if (ready || _c.isUpdatingAll) ..._updatesBar(context),
        if (blockedReason != null)
          StoreBody.block(_BlockedNote(blockedReason), top: 6, bottom: 4),
        if (_c.filtered.isEmpty)
          StoreBody.block(_noResults(context))
        else
          StoreQueryScope(
            query: _c.search,
            child: _grid(context, blocked: blockedReason != null),
          ),
        StoreBody.block(_advanced(context), top: 8),
      ],
    ];
  }

  Widget _syncProgress(BuildContext context) {
    final t = context.strings.plugins;
    return ListenableBuilder(
      listenable: _c.progress,
      builder: (context, _) => AppCard(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    t.syncingTitle,
                    style: AppTextStyles.rowTitle.copyWith(
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                ),
                ActionButton.ghost(
                  text: t.syncStopButton,
                  size: ActionButtonSize.sm,
                  onPressed:
                      _stopSync ? null : () => setState(() => _stopSync = true),
                ),
              ],
            ),
            const SizedBox(height: 8),
            InfoProgressRow(
              stage: _c.syncMessage ?? t.syncingOverlayStarting,
              progress: _c.syncProgress,
              warning: t.syncingHint,
            ),
            for (final warning in _c.syncWarnings) ...[
              const SizedBox(height: 4),
              Text(
                warning,
                style: AppTextStyles.meta.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _selectionBar({required bool blocked}) {
    final targets = _installTargets;
    return PluginSelectionBar(
      controller: _c,
      installable: targets.length,
      skipped: _c.selectedCount - targets.length,
      blocked: blocked,
      onInstall: () => unawaited(_installSelected()),
      onSaveGroup: () => unawaited(_saveGroup()),
    );
  }

  List<Widget> _updatesBar(BuildContext context) {
    final t = context.strings.plugins;
    final updatable = _c.sectionUpdates;
    final run = _c.updateAllRun;
    // התקנה מרובה של תוספים חדשים רצה גם כשאין עדכונים.
    if (updatable.isEmpty && run == null) return const [];
    final pending = _pendingUpdates;
    final names = [for (final plugin in pending) plugin.name];
    final deliverable = pending.any(_c.canDirectInstall);
    final stopping = _c.updateAllStopRequested;

    final Widget banner;
    if (run != null) {
      banner = NoticeBanner(
        kind: NoticeKind.banner,
        leading: const IconTile(icon: FluentIcons.arrow_sync_24_regular),
        title: t.updatingAllLabel(
            run.done + 1 > run.total ? run.total : run.done + 1, run.total),
        body: stopping ? t.updateAllStoppingLabel : null,
        below: AppProgressBar(value: run.done / run.total, thin: true),
        actions: [
          ActionButton.ghost(
            text: t.syncStopButton,
            size: ActionButtonSize.sm,
            onPressed: stopping ? null : _c.stopUpdateAll,
          ),
        ],
      );
    } else if (pending.isEmpty) {
      banner = NoticeBanner(
        kind: NoticeKind.banner,
        leading: const IconTile(icon: FluentIcons.send_24_regular),
        title: t.updatesSentTitle,
        body: t.updatesSentBody,
      );
    } else {
      banner = NoticeBanner(
        kind: NoticeKind.banner,
        leading: const IconTile(icon: FluentIcons.arrow_sync_24_regular),
        title: t.updatesAvailable(pending.length),
        body: t.updatesBarNames(t.joinNames(names)),
        actions: [
          if (deliverable)
            ActionButton.recommended(
              text: t.updateAllButton,
              onPressed: _blockedReason(context) != null
                  ? null
                  : () => unawaited(_updateAll()),
            ),
        ],
      );
    }
    return [StoreBody.block(banner, bottom: 2)];
  }

  /// "תוספים" ו"הרחבות", עם ההודעה הקבועה בלשונית ההרחבות.
  Widget _sections(BuildContext context) {
    final t = context.strings.plugins;
    final independent = _c.section == PluginStoreSection.independent;
    final shown = _c.filtered;
    final marked = shown.any((p) => p.trustMark != PluginTrustMark.none);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: AppSegmentedControl<PluginStoreSection>(
            key: const ValueKey('store.sections'),
            options: [
              SegmentOption(
                value: PluginStoreSection.verified,
                label: t.sectionVerifiedTitle,
              ),
              SegmentOption(
                value: PluginStoreSection.independent,
                label: t.sectionIndependentTitle,
              ),
            ],
            currentValue: _c.section,
            onChanged: _c.setSection,
          ),
        ),
        const SizedBox(height: 10),
        if (independent)
          NoticeBanner(
            key: const ValueKey('store.independentNotice'),
            leading: const IconTile(icon: FluentIcons.info_24_regular),
            title: t.sectionIndependentTitle,
            body: t.independentPluginsNotice,
          )
        else
          StoreNote(t.sectionVerifiedSubtitle),
        if (_c.updatablePlugins
                .where(
                    (p) => !_c.inActiveSection(p) && !_c.isAwaitingInstallOf(p))
                .length
            case final elsewhere when elsewhere > 0) ...[
          const SizedBox(height: 6),
          StoreNote(t.otherSectionUpdates(elsewhere)),
        ],
        if (marked) ...[
          const SizedBox(height: 8),
          PluginTrustLegend(plugins: shown),
        ],
      ],
    );
  }

  Widget _noResults(BuildContext context) {
    final t = context.strings.plugins;
    final other = _c.section == PluginStoreSection.verified
        ? PluginStoreSection.independent
        : PluginStoreSection.verified;
    final switchSection = ActionButton.neutral(
      text: t.showInOtherSectionButton,
      onPressed: () => _c.setSection(other),
    );
    if (_c.hasSections && !_c.plugins.any(_c.inActiveSection)) {
      return EmptyState(
        icon: FluentIcons.puzzle_piece_24_regular,
        quiet: true,
        title: t.sectionEmptyTitle,
        actions: [switchSection],
      );
    }
    final query = _c.search.trim();
    final newOnly = _c.installFilter == PluginInstallFilter.newOnes;
    return EmptyState(
      icon: FluentIcons.search_24_regular,
      quiet: true,
      title: query.isNotEmpty
          ? t.noResultsForQuery(query)
          : newOnly
              ? t.noNewPluginsTitle
              : t.noResultsTitle,
      body: query.isEmpty && newOnly ? t.noNewPluginsBody : t.noResultsBody,
      actions: [
        if (_c.matchesInOtherSection > 0) switchSection,
        ActionButton.neutral(
            text: t.clearFiltersButton, onPressed: _clearFilters),
      ],
    );
  }

  Widget _grid(BuildContext context, {required bool blocked}) {
    final plugins = _c.filtered;
    return SliverGrid.builder(
      gridDelegate: StoreGridDelegate(
        textScale: MediaQuery.textScalerOf(context).scale(1),
      ),
      itemCount: plugins.length,
      itemBuilder: (context, index) {
        final plugin = plugins[index];
        return PluginStoreCard(
          plugin: plugin,
          controller: _c,
          state: pluginCardStateOf(
            _c,
            plugin,
            busy: _c.isDelivering(plugin),
            otzariaInstalled: widget.otzariaInstalled,
            online: widget.online,
          ),
          isNew: _c.isNewThisRun(plugin),
          blocked: blocked,
          online: widget.online,
          selected: _c.isSelected(plugin),
          onSelectedChanged: (_) => _c.toggleSelected(plugin),
          onOpenDetail: () => _select(plugin.id),
          onSave: () => _save(plugin),
          onInstall: () => _install(plugin),
        );
      },
    );
  }

  Widget _advanced(BuildContext context) {
    final t = context.strings.plugins;
    return AdvancedSection(
      title: context.strings.pages.advancedTitle,
      summary: StoreAppExportButton.isSupported
          ? t.advancedSummary
          : t.reloadRowTitle,
      child: RowsCard(
        children: [
          if (StoreAppExportButton.isSupported)
            AppRow(
              title: t.storeAppButton,
              subtitle: t.storeAppRowBody,
              trailing: StoreAppExportButton(
                controller: _c,
                busyElsewhere: widget.busyElsewhere ||
                    _c.isUpdatingAll ||
                    _c.isReadingMirror,
                onExport: () => unawaited(runStoreAppExport(context, _c)),
              ),
              below:
                  _c.isExporting ? StoreAppCopyProgress(controller: _c) : null,
            ),
          AppRow(
            title: t.reloadRowTitle,
            subtitle: _blockedReason(context) ??
                (_c.pluginsDir == null ? t.syncDirUnknownTooltip : null),
            below: _c.pluginsDir == null ? null : PathText(_c.pluginsDir!),
            trailing: ActionButton.neutral(
              text: t.reloadButton,
              icon: FluentIcons.arrow_clockwise_20_regular,
              onPressed: _blockedReason(context) == null ? _c.load : null,
            ),
          ),
        ],
      ),
    );
  }
}

/// שורת ההסבר מעל הרשת כשהפעולות מושבתות.
class _BlockedNote extends StatelessWidget {
  const _BlockedNote(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      children: [
        Icon(FluentIcons.info_16_regular, size: 16, color: cs.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: AppTextStyles.meta.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}
