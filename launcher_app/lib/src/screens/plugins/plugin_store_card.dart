import 'package:flutter/material.dart';
import 'package:plugins_manager/plugins_manager.dart';

import '../../controllers/plugins_module_controller.dart';
import '../store_kit/store_kit.dart';
import 'plugin_selection_bar.dart';
import 'plugin_visuals.dart';

/// כרטיס תוסף ברשת החנות — כמו `PluginCard` שבאתר: סמל, שם, מטא, שתי שורות
/// תיאור ופעולה אחת לפי המצב. תגיות ותאריך — רק בדף הפרטים.
class PluginStoreCard extends StatelessWidget {
  const PluginStoreCard({
    super.key,
    required this.plugin,
    required this.controller,
    required this.state,
    required this.onOpenDetail,
    required this.onSave,
    required this.onInstall,
    this.isNew = false,
    this.blocked = false,
    this.online,
    this.selected = false,
    this.onSelectedChanged,
  });

  final StorePlugin plugin;
  final PluginsModuleController controller;
  final PluginCardState state;
  final VoidCallback onOpenDetail;
  final VoidCallback onSave;
  final VoidCallback onInstall;
  final bool isNew;

  /// "עדכון הכול" רץ — כפתורי הכרטיסים מושבתים בינתיים.
  final bool blocked;

  /// `true` — יש אינטרנט, וקובץ חסר יירד מיד בהתקנה.
  final bool? online;

  /// הסימון להתקנה מרובה; בלי [onSelectedChanged] אין תיבה בכרטיס.
  final bool selected;
  final ValueChanged<bool>? onSelectedChanged;

  @override
  Widget build(BuildContext context) {
    return StoreItemCard(
      icon: StoreIcon(imagePath: controller.assetPath(plugin.imagePath)),
      title: plugin.name,
      meta: PluginMeta(controller: controller, plugin: plugin, isNew: isNew),
      description: plugin.shortDescription,
      onTap: onOpenDetail,
      selection: onSelectedChanged == null
          ? null
          : PluginSelectBox(
              name: plugin.name,
              selected: selected,
              onChanged: onSelectedChanged!,
            ),
      action: PluginAction(
        controller: controller,
        plugin: plugin,
        state: state,
        onInstall: onInstall,
        onSave: onSave,
        blocked: blocked,
      ),
      note: pluginNoteOf(context, controller, plugin, state, online: online),
    );
  }
}
