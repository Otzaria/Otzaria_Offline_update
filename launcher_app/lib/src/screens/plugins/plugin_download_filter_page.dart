import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:math' as math;

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:plugins_manager/plugins_manager.dart';

import '../../controllers/plugins_module_controller.dart';
import '../../services/byte_size.dart';
import '../../services/store_search.dart';
import '../../theme/theme_exports.dart';
import '../../widgets/widgets_exports.dart';
import '../store_kit/store_kit.dart';

/// מקסימום שמות בדיאלוג המחיקה — השאר נספרים ("ועוד N").
const int _namesInConfirm = 8;

/// בחירת התוספים שמורידים לכונן (`PluginFilterRoute`). הרשימה החיה באה
/// מהאתר; בלי רשת אין מה לבחור, ולכן אין כאן מצב לא מקוון.
class PluginDownloadFilterPage extends StatefulWidget {
  const PluginDownloadFilterPage({
    super.key,
    required this.controller,
    required this.onDone,
    this.readOnly = false,
  });

  final PluginsModuleController controller;

  /// אחרי שמירה מוצלחת — חזרה לדף ההגדרות.
  final VoidCallback onDone;
  final bool readOnly;

  @override
  State<PluginDownloadFilterPage> createState() =>
      _PluginDownloadFilterPageState();
}

class _PluginDownloadFilterPageState extends State<PluginDownloadFilterPage> {
  final _search = TextEditingController();

  PluginSelectionSnapshot? _snapshot;
  Object? _error;
  bool _loading = true;
  bool _saving = false;

  Map<String, bool> _draft = {};
  Set<String> _excluded = {};
  String _query = '';

  /// slug של קטגוריה שבה התצוגה מצומצמת; `null` — כל התוספים.
  String? _view;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final snapshot = await widget.controller.fetchSelection();
      if (!mounted) return;
      final filter = snapshot.filter;
      setState(() {
        _snapshot = snapshot;
        _draft = {
          for (final plugin in snapshot.plugins)
            plugin.id: !filter.isActive ||
                filter.decide(plugin.id, plugin.categorySlugs) ==
                    PluginDownloadDecision.include,
        };
        _excluded = {...filter.excludedCategories};
        _view = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _snapshot = null;
        _error = e;
        _loading = false;
      });
    }
  }

  List<StorePlugin> get _shown {
    final snapshot = _snapshot;
    if (snapshot == null) return const [];
    final query = normalizeStoreQuery(_query);
    return [
      for (final plugin in snapshot.plugins)
        if ((_view == null || plugin.categorySlugs.contains(_view)) &&
            (query.isEmpty ||
                [
                  plugin.name,
                  plugin.shortDescription,
                  plugin.author,
                  ...plugin.tags,
                ].any((field) => storeTextMatches(field, query))))
          plugin,
    ];
  }

  void _setAll(Iterable<StorePlugin> plugins, bool value) => setState(() {
        for (final plugin in plugins) {
          _draft[plugin.id] = value;
        }
        if (!value) return;
        final all = _snapshot?.plugins ?? const <StorePlugin>[];
        _excluded.removeWhere((slug) {
          final members = all.where((p) => p.categorySlugs.contains(slug));
          return members.isNotEmpty &&
              members.every((p) => _draft[p.id] ?? true);
        });
      });

  void _toggleCategory(String slug, bool included) {
    final plugins = _snapshot?.plugins.where(
      (plugin) => plugin.categorySlugs.contains(slug),
    );
    setState(() {
      if (included) {
        _excluded.remove(slug);
      } else {
        _excluded.add(slug);
      }
      for (final plugin in plugins ?? const <StorePlugin>[]) {
        _draft[plugin.id] = included;
      }
    });
  }

  /// החלטות שלא הוצגו ברשימה החיה נשמרות, ותוסף שבכונן בלי החלטה נשאר.
  PluginDownloadFilter _filterOf(PluginSelectionSnapshot snapshot) {
    if (snapshot.plugins.every((p) => _draft[p.id] ?? true)) {
      return PluginDownloadFilter.none;
    }
    final decisions = {...snapshot.filter.decisions};
    for (final plugin in snapshot.plugins) {
      decisions[plugin.id] = _draft[plugin.id] ?? true;
    }
    for (final plugin in widget.controller.plugins) {
      decisions.putIfAbsent(plugin.id, () => true);
    }
    return PluginDownloadFilter(
      decisions: decisions,
      excludedCategories: {..._excluded},
    );
  }

  Future<void> _save({bool clear = false}) async {
    final snapshot = _snapshot;
    if (_saving || widget.readOnly || snapshot == null) return;
    final t = AppL10n.strings.pluginFilter;
    final blocked = widget.controller.filterChangeBlockedReason;
    if (blocked != null) {
      UiSnack.showError(blocked);
      return;
    }
    final before = (draft: _draft, excluded: _excluded);
    if (clear) {
      setState(() {
        _draft = {for (final plugin in snapshot.plugins) plugin.id: true};
        _excluded = {};
      });
    }
    setState(() => _saving = true);
    try {
      final next = _filterOf(snapshot);
      final impact = await widget.controller.downloadFilterImpact(next);
      if (!mounted) return;
      if (!impact.isEmpty && !await _confirmDelete(impact)) {
        if (mounted && clear) {
          setState(() {
            _draft = before.draft;
            _excluded = before.excluded;
          });
        }
        return;
      }
      if (!mounted) return;
      await widget.controller.applyDownloadFilter(
        next,
        confirmedRemovals: {for (final entry in impact.removed) entry.id},
      );
      UiSnack.show(next.isActive ? t.saved : t.savedFilterOff);
      if (mounted) widget.onDone();
    } on PluginMirrorBusy catch (e) {
      UiSnack.showError(e.message);
    } catch (e) {
      UiSnack.showError(t.saveFailed('$e'));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool> _confirmDelete(PluginFilterImpact impact) {
    final t = context.strings.pluginFilter;
    final count = impact.removed.length;
    return showWarningDialog(
      context: context,
      title: t.confirmDeleteTitle(count),
      content: t.confirmDeleteBody(
        [for (final entry in impact.removed.take(_namesInConfirm)) entry.name],
        math.max(0, count - _namesInConfirm),
        formatBytes(impact.totalBytes),
      ),
      confirmText: t.confirmDeleteButton,
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.strings.pluginFilter;
    final snapshot = _snapshot;
    final body = StoreBody(
      slivers: [
        StoreBody.block(
          StorePageHead(
            title: t.pageTitle,
            description: snapshot == null ? null : t.pageIntro,
          ),
        ),
        if (_loading)
          StoreBody.block(_loadingState(t))
        else if (snapshot == null)
          StoreBody.block(_failureState(t))
        else
          ..._selection(context, snapshot),
      ],
    );
    if (snapshot == null) return body;
    return Column(
      children: [
        Expanded(child: body),
        _saveBar(context, snapshot),
      ],
    );
  }

  Widget _loadingState(PluginFilterStrings t) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 40),
        child: Column(
          children: [
            const SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(strokeWidth: 3),
            ),
            const SizedBox(height: 16),
            Text(
              t.loading,
              style: AppTextStyles.body.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );

  Widget _failureState(PluginFilterStrings t) {
    final error = _error;
    final details = error is PluginStoreShabbatException
        ? error.message
        : t.errorDetails('$error');
    final notNetwork = error is StateError || error is FileSystemException;
    return Column(
      children: [
        EmptyState(
          icon: notNetwork
              ? FluentIcons.error_circle_24_regular
              : FluentIcons.wifi_off_24_regular,
          title: notNetwork ? t.loadFailedTitle : t.offlineTitle,
          body: notNetwork ? null : t.offlineBody,
          actions: [
            ActionButton.recommended(
              text: t.retry,
              icon: FluentIcons.arrow_sync_20_regular,
              onPressed: () => unawaited(_load()),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Text(
          details,
          textAlign: TextAlign.center,
          style: AppTextStyles.small.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  List<Widget> _selection(
    BuildContext context,
    PluginSelectionSnapshot snapshot,
  ) {
    final t = context.strings.pluginFilter;
    final shown = _shown;
    final names = {
      for (final category in snapshot.categories) category.slug: category.name,
    };
    return [
      StoreBody.block(_searchField(context, t), bottom: 12),
      StoreBody.block(_viewChips(context, snapshot, t), bottom: 16),
      if (_categoriesWithPlugins(snapshot).isNotEmpty)
        StoreBody.block(_categoriesBlock(context, snapshot, t), bottom: 16),
      StoreBody.block(_shownActions(context, shown, t), bottom: 12),
      if (shown.isEmpty)
        StoreBody.block(
          EmptyState(
            icon: FluentIcons.search_24_regular,
            quiet: true,
            title: t.noResults,
          ),
        )
      else
        StoreQueryScope(
          query: _query.trim(),
          child: SliverGrid.builder(
            gridDelegate: StoreGridDelegate(
              textScale: MediaQuery.textScalerOf(context).scale(1),
            ),
            itemCount: shown.length,
            itemBuilder: (context, index) =>
                _card(context, snapshot, shown[index], names, t),
          ),
        ),
    ];
  }

  List<PluginStoreCategory> _categoriesWithPlugins(
    PluginSelectionSnapshot snapshot,
  ) =>
      [
        for (final category in snapshot.categories)
          if (snapshot.plugins.any(
            (plugin) => plugin.categorySlugs.contains(category.slug),
          ))
            category,
      ];

  Widget _searchField(BuildContext context, PluginFilterStrings t) {
    final cs = Theme.of(context).colorScheme;
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _search,
      builder: (context, value, _) => RtlTextField(
        controller: _search,
        onChanged: (text) => setState(() => _query = text),
        decoration: InputDecoration(
          hintText: t.searchHint,
          constraints: const BoxConstraints(
            minHeight: AppTokens.buttonHeight,
            maxHeight: AppTokens.buttonHeight,
          ),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          prefixIcon: Icon(
            FluentIcons.search_20_regular,
            size: 20,
            color: cs.onSurfaceVariant,
          ),
          suffixIcon: value.text.isEmpty
              ? null
              : AppIconButton(
                  icon: FluentIcons.dismiss_20_regular,
                  tooltip: context.strings.plugins.clearSearchTooltip,
                  small: true,
                  onPressed: () {
                    _search.clear();
                    setState(() => _query = '');
                  },
                ),
        ),
      ),
    );
  }

  Widget _viewChips(
    BuildContext context,
    PluginSelectionSnapshot snapshot,
    PluginFilterStrings t,
  ) =>
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          StoreCategoryChip(
            label: t.allPlugins,
            count: snapshot.plugins.length,
            selected: _view == null,
            onTap: () => setState(() => _view = null),
          ),
          for (final category in _categoriesWithPlugins(snapshot))
            StoreCategoryChip(
              label: category.name,
              count: snapshot.plugins
                  .where((p) => p.categorySlugs.contains(category.slug))
                  .length,
              selected: _view == category.slug,
              onTap: () => setState(() => _view = category.slug),
            ),
        ],
      );

  Widget _categoriesBlock(
    BuildContext context,
    PluginSelectionSnapshot snapshot,
    PluginFilterStrings t,
  ) =>
      AppCard(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              t.categoriesTitle,
              style: AppTextStyles.cardTitle.copyWith(
                color: Theme.of(context).colorScheme.onSurface,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              t.categoriesHint,
              style: AppTextStyles.small.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 24,
              children: [
                for (final category in _categoriesWithPlugins(snapshot))
                  ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 180),
                    child: IntrinsicWidth(
                      child: FormCheckRow(
                        key: ValueKey('pluginFilter.category.${category.slug}'),
                        label: category.name,
                        value: !_excluded.contains(category.slug),
                        onChanged: (included) =>
                            _toggleCategory(category.slug, included),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      );

  Widget _shownActions(
    BuildContext context,
    List<StorePlugin> shown,
    PluginFilterStrings t,
  ) =>
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          ActionButton.neutral(
            text: t.selectShown,
            icon: FluentIcons.checkmark_circle_20_regular,
            size: ActionButtonSize.sm,
            onPressed: shown.isEmpty ? null : () => _setAll(shown, true),
          ),
          ActionButton.neutral(
            text: t.clearShown,
            icon: FluentIcons.dismiss_circle_20_regular,
            size: ActionButtonSize.sm,
            onPressed: shown.isEmpty ? null : () => _setAll(shown, false),
          ),
        ],
      );

  Widget _card(
    BuildContext context,
    PluginSelectionSnapshot snapshot,
    StorePlugin plugin,
    Map<String, String> categoryNames,
    PluginFilterStrings t,
  ) {
    final included = _draft[plugin.id] ?? true;
    final isNew = snapshot.filter.isActive &&
        snapshot.filter.decide(plugin.id, plugin.categorySlugs) ==
            PluginDownloadDecision.undecided;
    final categories = [
      for (final slug in plugin.categorySlugs)
        if (categoryNames[slug] case final name?) name,
    ].join(' · ');
    void toggle() => setState(() => _draft[plugin.id] = !included);
    return StoreItemCard(
      key: ValueKey('pluginFilter.plugin.${plugin.id}'),
      icon: StoreIcon(
        imagePath: widget.controller.assetPath(
          widget.controller.byId(plugin.id)?.imagePath,
        ),
      ),
      title: plugin.name,
      meta: StoreMetaLine(
        items: [
          if (isNew) StoreMetaChip(t.newBadge, tonal: true),
          if (categories.isNotEmpty) StoreMetaItem(categories),
        ],
      ),
      description: plugin.shortDescription,
      onTap: toggle,
      action: FormCheckRow(
        label: t.downloadCheckbox,
        value: included,
        onChanged: (_) => toggle(),
      ),
    );
  }

  Widget _saveBar(BuildContext context, PluginSelectionSnapshot snapshot) {
    final t = context.strings.pluginFilter;
    final cs = Theme.of(context).colorScheme;
    final selected = snapshot.plugins.where((p) => _draft[p.id] ?? true).length;
    const page = LayoutConstraints.pagePadding;
    return Material(
      color: cs.surface,
      child: Padding(
        padding: EdgeInsets.fromLTRB(page.left, 12, page.right, 12),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: LayoutConstraints.wideContentMaxWidth,
            ),
            child: Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: WrapAlignment.spaceBetween,
              children: [
                Text(
                  t.selectedSummary(selected, snapshot.plugins.length),
                  style: AppTextStyles.body.copyWith(color: cs.onSurface),
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (snapshot.filter.isActive)
                      ActionButton.ghost(
                        text: t.clearFilter,
                        onPressed: _saving || widget.readOnly
                            ? null
                            : () => unawaited(_save(clear: true)),
                      ),
                    ActionButton.recommended(
                      text: t.save,
                      isLoading: _saving,
                      onPressed: _saving || widget.readOnly
                          ? null
                          : () => unawaited(_save()),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
