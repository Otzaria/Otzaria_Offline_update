import 'package:equatable/equatable.dart';

enum PluginDownloadDecision { include, exclude, undecided }

/// מה מוריד הסנכרון מהאתר אל הכונן. נשמר **על הכונן**, ליד הקטלוג, כי הכונן
/// עובר בין מחשבים מקוונים. בלי סינון פעיל כל תוסף יורד, כמו תמיד.
class PluginDownloadFilter extends Equatable {
  const PluginDownloadFilter({
    this.decisions = const {},
    this.excludedCategories = const {},
  });

  static const PluginDownloadFilter none = PluginDownloadFilter();

  /// מזהה תוסף בקטלוג -> `true` להוריד, `false` לא להוריד.
  final Map<String, bool> decisions;

  /// slugs של קטגוריות שתוספים חדשים שכולן שלהם נשארים בחוץ.
  final Set<String> excludedCategories;

  bool get isActive =>
      decisions.containsValue(false) || excludedCategories.isNotEmpty;

  /// תוסף שהמשתמש עוד לא החליט עליו ([PluginDownloadDecision.undecided]) אינו
  /// יורד עד שיחליט.
  PluginDownloadDecision decide(
    String pluginId,
    Iterable<String> categorySlugs,
  ) {
    if (!isActive) return PluginDownloadDecision.include;
    final decided = decisions[pluginId];
    if (decided != null) {
      return decided
          ? PluginDownloadDecision.include
          : PluginDownloadDecision.exclude;
    }
    final slugs = categorySlugs.toList(growable: false);
    if (slugs.isNotEmpty && slugs.every(excludedCategories.contains)) {
      return PluginDownloadDecision.exclude;
    }
    return PluginDownloadDecision.undecided;
  }

  bool allows(String pluginId, Iterable<String> categorySlugs) =>
      decide(pluginId, categorySlugs) == PluginDownloadDecision.include;

  Map<String, dynamic> toJson() => {
        'version': 1,
        'plugins': decisions,
        'excludedCategories': excludedCategories.toList()..sort(),
      };

  /// שדה פגום נופל לברירת המחדל שלו; ערך שאינו בוליאני מדולג.
  factory PluginDownloadFilter.fromJson(Object? json) {
    if (json is! Map) return none;
    final rawPlugins = json['plugins'];
    final rawCategories = json['excludedCategories'];
    return PluginDownloadFilter(
      decisions: {
        if (rawPlugins is Map)
          for (final entry in rawPlugins.entries)
            if (entry.key is String && entry.value is bool)
              entry.key as String: entry.value as bool,
      },
      excludedCategories: {
        if (rawCategories is List)
          for (final slug in rawCategories)
            if (slug is String && slug.isNotEmpty) slug,
      },
    );
  }

  @override
  List<Object?> get props => [decisions, excludedCategories];
}
