import 'store_plugin.dart';

/// הסימון שליד שם התוסף בחנות. ההכרעה של האתר: מאומת גובר על בינה מלאכותית.
enum PluginTrustMark { verified, aiTorahContent, none }

/// שתי הלשוניות של החנות: מה שצוות אוצריא אישר, וכל השאר.
enum PluginStoreSection { verified, independent }

extension PluginTrust on StorePlugin {
  PluginTrustMark get trustMark => isVerified
      ? PluginTrustMark.verified
      : aiTorahContent
          ? PluginTrustMark.aiTorahContent
          : PluginTrustMark.none;

  PluginStoreSection get section =>
      isVerified ? PluginStoreSection.verified : PluginStoreSection.independent;
}

/// אתר ישן אינו שולח `isVerified` כלל, ואז אין לשוניות ואין סימונים —
/// אחרת כל החנות הייתה נופלת ל"תוספים עצמאיים".
bool hasTrustMarks(Iterable<StorePlugin> plugins) =>
    plugins.any((plugin) => plugin.trustMarksKnown);
