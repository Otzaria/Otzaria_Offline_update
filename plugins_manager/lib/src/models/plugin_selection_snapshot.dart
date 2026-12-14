import 'plugin_download_filter.dart';
import 'plugin_store_category.dart';
import 'store_plugin.dart';

/// מה שהאתר מציע כרגע לצד מה שנבחר ומה שכבר על הכונן — לבחירת התוספים.
class PluginSelectionSnapshot {
  const PluginSelectionSnapshot({
    required this.plugins,
    required this.categories,
    required this.filter,
    required this.onDrive,
  });

  final List<StorePlugin> plugins;
  final List<PluginStoreCategory> categories;
  final PluginDownloadFilter filter;

  /// מזהי התוספים שקבציהם כבר על הכונן.
  final Set<String> onDrive;
}
