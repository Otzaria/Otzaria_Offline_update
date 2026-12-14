import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';

import '../../controllers/plugins_module_controller.dart';
import '../../services/failure_text.dart';
import '../../services/plugin_groups_store.dart';
import '../../theme/theme_exports.dart';
import '../../widgets/widgets_exports.dart';
import '../store_kit/store_kit.dart';

/// הריבוע הקטן שבכרטיס התוסף: סימון להתקנה מרובה.
class PluginSelectBox extends StatelessWidget {
  const PluginSelectBox({
    super.key,
    required this.name,
    required this.selected,
    required this.onChanged,
  });

  final String name;
  final bool selected;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: context.strings.plugins.selectPluginTooltip(name),
      child: Semantics(
        checked: selected,
        label: context.strings.plugins.selectPluginTooltip(name),
        child: SizedBox(
          width: 24,
          height: 24,
          child: Checkbox(
            value: selected,
            onChanged: (next) => onChanged(next ?? false),
          ),
        ),
      ),
    );
  }
}

/// מעל הרשימה: מה מסומן, "התקנת כל המסומנים", שמירה כקבוצה, והקבוצות השמורות.
class PluginSelectionBar extends StatelessWidget {
  const PluginSelectionBar({
    super.key,
    required this.controller,
    required this.installable,
    required this.skipped,
    required this.blocked,
    required this.onInstall,
    required this.onSaveGroup,
  });

  final PluginsModuleController controller;

  /// כמה מהמסומנים אפשר לשלוח לאוצריא עכשיו, וכמה לא.
  final int installable;
  final int skipped;

  /// הסנכרון, הייצוא או רצף מסירות רצים — ההתקנה מושבתת.
  final bool blocked;
  final VoidCallback onInstall;
  final VoidCallback onSaveGroup;

  @override
  Widget build(BuildContext context) {
    final t = context.strings.plugins;
    final count = controller.selectedCount;
    final groups = controller.groups;
    if (count == 0 && groups.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (count > 0)
          NoticeBanner(
            kind: NoticeKind.banner,
            leading: const IconTile(icon: FluentIcons.checkmark_24_regular),
            title: t.selectedCount(count),
            body: installable == 0
                ? t.selectedNothingToInstallBody
                : t.selectedInstallableBody(installable, skipped),
            below: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ActionButton.recommended(
                  text: t.installSelectedButton,
                  icon: FluentIcons.arrow_download_20_regular,
                  onPressed: blocked || installable == 0 ? null : onInstall,
                ),
                ActionButton.neutral(
                  text: t.saveGroupButton,
                  icon: FluentIcons.save_20_regular,
                  onPressed: controller.groupsReadOnly ? null : onSaveGroup,
                ),
                ActionButton.ghost(
                  text: t.selectAllShownButton,
                  onPressed: () =>
                      controller.selectPlugins(controller.filtered),
                ),
                ActionButton.ghost(
                  text: t.clearSelectionButton,
                  onPressed: controller.clearSelection,
                ),
              ],
            ),
          ),
        if (groups.isNotEmpty) _groups(context),
      ],
    );
  }

  Widget _groups(BuildContext context) {
    final t = context.strings.plugins;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            t.groupsLabel,
            style: AppTextStyles.small.copyWith(color: cs.onSurfaceVariant),
          ),
          for (final group in controller.groups)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Tooltip(
                    message: group.name,
                    child: StoreFilterChip(
                      label: t.groupChipLabel(group.name, group.ids.length),
                      selected: controller.isGroupSelected(group),
                      onTap: () => controller.applyGroup(group),
                    ),
                  ),
                ),
                AppIconButton(
                  icon: FluentIcons.delete_20_regular,
                  tooltip: t.deleteGroupTooltip(group.name),
                  small: true,
                  onPressed: controller.groupsReadOnly
                      ? null
                      : () => _confirmDelete(context, group),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Future<void> _confirmDelete(BuildContext context, PluginGroup group) async {
    final t = context.strings.plugins;
    final confirmed = await showTwoActionsDialog(
      context: context,
      title: t.deleteGroupPrompt(group.name),
      confirmText: t.deleteGroupConfirm,
    );
    if (!confirmed) return;
    try {
      await controller.deleteGroup(group);
    } catch (error) {
      if (context.mounted) UiSnack.showError(describeFailure(error));
    }
  }
}

/// שם לקבוצה חדשה, או `null` בביטול.
Future<String?> showSaveGroupDialog(BuildContext context) => showDialog<String>(
      context: context,
      builder: (_) => const _SaveGroupDialog(),
    );

class _SaveGroupDialog extends StatefulWidget {
  const _SaveGroupDialog();

  @override
  State<_SaveGroupDialog> createState() => _SaveGroupDialogState();
}

class _SaveGroupDialogState extends State<_SaveGroupDialog> {
  final _name = TextEditingController();
  bool _missing = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _missing = true);
      return;
    }
    Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.strings.plugins;
    final cs = Theme.of(context).colorScheme;
    return AppDialog.custom(
      title: t.saveGroupTitle,
      customContent: Flexible(
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(t.saveGroupIntro),
              const SizedBox(height: 16),
              Text(
                t.groupNameLabel,
                style: AppTextStyles.sectionLabel.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              Semantics(
                label: t.groupNameLabel,
                child: RtlTextField(
                  controller: _name,
                  autofocus: true,
                  onChanged: (_) {
                    if (_missing) setState(() => _missing = false);
                  },
                  onSubmitted: (_) => _save(),
                ),
              ),
              if (_missing) ...[
                const SizedBox(height: 6),
                Text(
                  t.groupNameRequired,
                  style: AppTextStyles.rowSub.copyWith(color: cs.error),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        ActionButton.ghost(
          text: context.strings.common.cancel,
          onPressed: () => Navigator.of(context).pop(),
        ),
        ActionButton.recommended(
          text: t.saveGroupConfirm,
          onPressed: _save,
        ),
      ],
    );
  }
}
