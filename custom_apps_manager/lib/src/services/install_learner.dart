import 'package:path/path.dart' as p;

import '../models/app_descriptor.dart';
import '../models/app_detect_rules.dart';
import '../models/learned_install.dart';
import '../models/registry_display_name_pattern.dart';

/// רישום הסרה של ווינדוס, כפי שהלמידה צריכה אותו.
///
/// שקוף למי שקורא את `WindowsInstallRegistry.entries()` בלאנצ'ר — החבילה
/// הזו אינה תלויה ב-`otzaria_manager` ואינה יכולה לקבל את הטיפוס שלו.
class UninstallEntry {
  const UninstallEntry({
    required this.keyName,
    required this.displayName,
    this.installDir,
  });

  /// שם המפתח תחת `…\Uninstall`. **זו הזהות שמשווים לפניה ואחריה** — ה-
  /// `DisplayName` מכיל בדרך כלל את מספר הגרסה, ולכן משתנה עם כל עדכון.
  final String keyName;

  final String displayName;

  /// תיקיית ההתקנה, או `null` כשהמתקין לא רשם אחת שקיימת בפועל.
  final String? installDir;
}

/// כל רישומי ההסרה שיש **כרגע**. מוזרק, כמו שאר התפרים של החבילה: הקריאה
/// דורשת win32, והלאנצ'ר כבר מחזיק אותה.
typedef UninstallEntriesLookup = Future<List<UninstallEntry>> Function();

/// מחזיר את נתיב ההרצה של התוכנה בתוך [dir], או `null`.
///
/// [nameHints] הם רמזים לשם — שם התוכנה ושם קובץ ההתקנה. גם הוא מוזרק, כדי
/// שהמימוש יהיה `OtzariaAppLocator` הקיים והמאומת ולא סורק שני: **"ה-exe
/// הראשון בתיקייה" הוא באג מתועד** בריפו הזה (`crashpad_handler.exe`, שגם
/// מקדים באלף-בית וגם נושא שדה גרסה משל עצמו).
typedef LearnedExeLookup = Future<String?> Function(
  String dir,
  List<String> nameHints,
);

/// לומד **כיצד לזהות** תוכנה נוספת, מיד אחרי שהותקנה בפעם הראשונה.
///
/// זה קיים כדי שהטופס לא ישאל שתי שאלות שאי אפשר לענות עליהן: "לאן התוכנה
/// מותקנת" ו"איך נקרא קובץ ההרצה שלה". במחשב המקוון, שבו מוסיפים את התוכנה,
/// היא בכלל אינה מותקנת — אין על מה להצביע. אחרי ההתקנה במחשב המנותק שתי
/// התשובות שוכבות על הדיסק, וכאן הן נאספות.
///
/// **מה שנלמד נכתב לרשומה, ולכן הוא חייב להיות בלתי-תלוי במחשב:** שם קובץ
/// ההרצה ותבנית ה-`DisplayName` הם עובדות על התוכנה, ונוסעות היטב על הכונן.
/// **תיקיית ההתקנה אינה כזו** — היא נרשמת ל-`locations.json` שהוא פר-מחשב
/// (ראו `KnownLocationsStore`), ולא לרשומה. רשומה שנוסעת ומכריזה על נתיב
/// מוחלט היא בדיוק המחלה של `otzaria_install_state.json`.
class InstallLearner {
  const InstallLearner({
    this.lookupUninstallEntries,
    this.lookupExe,
    this.onStart,
    Future<void> Function(Duration)? sleep,
    this.timeout = defaultTimeout,
    this.firstPollDelay = defaultFirstPollDelay,
    this.maxPollDelay = defaultMaxPollDelay,
    this.settle = defaultSettle,
  }) : _sleep = sleep;

  /// נקרא כשהלמידה מתחילה בפועל — כלומר יש מה ללמוד ומתחילה ההמתנה לרישום.
  /// הממשק תולה בזה הודעה, כי ההמתנה יכולה להימשך עד [timeout] ובלי הודעה
  /// היא נראית כתקיעה.
  final void Function()? onStart;

  /// `null` בפלטפורמה בלי רג'יסטרי — אז נשארים עם מסלול הגיבוי לפי תיקייה.
  final UninstallEntriesLookup? lookupUninstallEntries;

  final LearnedExeLookup? lookupExe;

  final Future<void> Function(Duration)? _sleep;

  /// כמה זמן להמתין להופעת רישום ההסרה.
  ///
  /// ⚠️ **קוד יציאה 0 אינו אומר שההתקנה הסתיימה.** `setup.exe` של Inno מחלץ
  /// עותק זמני ומשגר תהליך שני (ובוודאי כשיש הרמת הרשאות), ולכן התהליך
  /// שהרצנו עלול לחזור לפני שהרישום נכתב. צילום בודד מיד אחרי ההרצה היה
  /// קורא מוקדם מדי ולא לומד כלום.
  final Duration timeout;

  /// הסקירה החוזרת מתחילה מהיר ומאטה. סריקת הרג'יסטרי עולה ~200ms, ולולאה
  /// צמודה על פני דקה הייתה שורפת שניות CPU על תשובה שברוב הזמן לא השתנתה.
  final Duration firstPollDelay;
  final Duration maxPollDelay;
  final Duration settle;

  static const Duration defaultTimeout = Duration(seconds: 60);
  static const Duration defaultFirstPollDelay = Duration(milliseconds: 500);
  static const Duration defaultMaxPollDelay = Duration(seconds: 4);
  static const Duration defaultSettle = Duration(seconds: 10);

  /// מה שיש **לפני** ההתקנה. רשימה ריקה כשאין תפר — אז [learn] מדלג ישר
  /// למסלול הגיבוי לפי תיקיית ההתקנה המוצהרת.
  Future<List<UninstallEntry>> snapshot() async {
    final lookup = lookupUninstallEntries;
    if (lookup == null) return const [];
    try {
      return await lookup();
    } catch (_) {
      // אין הרשאה, או פלטפורמה אחרת. למידה שלא הצליחה אינה כשל התקנה.
      return const [];
    }
  }

  /// מה שנלמד, ממוזג לתוך כללי הזיהוי הקיימים, ולצידו התיקייה שהתגלתה.
  ///
  /// **שדה שהמשתמש מילא בעצמו לא נדרס.** הוא ראה את ההתקנה שלו ואנחנו לא;
  /// הלמידה ממלאת חורים, לא מתקנת אנשים. החריג: תבנית שרישום אחד תואם
  /// בשמו לתוכנה מראה שהיא שייכת לתוכנה אחרת.
  Future<LearnedInstall> learn({
    required AppDescriptor descriptor,
    required List<UninstallEntry> before,
    String? installerFileName,
  }) async {
    final rules = descriptor.detect;
    final hints = nameHintsFor(
      name: descriptor.name,
      repo: descriptor.github?.repo,
      installerFileName: installerFileName,
    );
    final contradicting = await _contradictingEntry(
      descriptor,
      before,
      hints,
      installerFileName,
    );
    final stale = contradicting != null;
    final needsPattern = _isBlank(rules.registryDisplayName) || stale;
    final needsExe = _isBlank(rules.exeName) || stale;
    if (!needsPattern && !needsExe) return const LearnedInstall();

    onStart?.call();
    final entry = contradicting ?? await _awaitFreshEntry(before, hints);

    final displayName = entry?.displayName;
    final learnedPattern = needsPattern && displayName != null
        ? RegistryDisplayNamePattern.fromDisplayName(displayName)
        : null;

    // התיקייה מהרג'יסטרי קודמת לזו שהמשתמש הצהיר עליה: היא רישום שהמתקין
    // כתב ברגע זה, ולא ניחוש שנרשם בטופס לפני שהתוכנה הייתה קיימת בכלל.
    final registryDir = entry?.installDir;
    if (stale && registryDir == null && !_isBlank(rules.exeName)) {
      return const LearnedInstall();
    }
    final dir = registryDir ?? descriptor.installDir;
    final (learnedExe, scannedExe) =
        needsExe && dir != null ? await _exeIn(dir, hints) : (null, false);
    // תבנית חדשה עם exe ישן תחסום ניסיון תיקון בהתקנה הבאה.
    if (stale && !scannedExe && !_isBlank(rules.exeName)) {
      return const LearnedInstall();
    }

    // ⚠️ רק התיקייה **מהרג'יסטרי** מוחזרת, ולא זו שבטופס: זו שבטופס כבר
    // מועמדת קבועה בזיהוי, ואילו זו מידע חדש שאין דרך אחרת להגיע אליו.
    // היא מוחזרת גם כשלא נלמד שום כלל — ראו [LearnedInstall.installDir].
    if (learnedPattern == null && learnedExe == null) {
      return LearnedInstall(installDir: registryDir);
    }
    return LearnedInstall(
      rules: AppDetectRules(
        exeName: learnedExe ??
            (stale && registryDir != null && scannedExe ? null : rules.exeName),
        registryDisplayName:
            learnedPattern ?? (stale ? null : rules.registryDisplayName),
        dirs: rules.dirs,
      ),
      installDir: registryDir,
    );
  }

  // רק רישום שנולד או שהשתנה בהתקנה, בהתאמה יחידה: רישום ישן שמזכיר את השם אינו עדות.
  Future<UninstallEntry?> _contradictingEntry(
    AppDescriptor descriptor,
    List<UninstallEntry> before,
    List<String> hints,
    String? installerFileName,
  ) async {
    final lookup = lookupUninstallEntries;
    if (lookup == null || before.isEmpty) return null;
    final pattern = descriptor.detect.registryDisplayName;
    if (!_patternUnrelatedToApp(pattern, hints)) return null;
    final identity = RegistryDisplayNamePattern.forAppNames([
      descriptor.name,
      if (descriptor.github != null) descriptor.github!.repo,
      if (installerFileName != null) _installerProductName(installerFileName),
    ]);
    if (identity == null) return null;
    try {
      final (fresh, changed) = _diff(await lookup(), before);
      final saved = RegistryDisplayNamePattern.compile(pattern);
      if (saved == null ||
          [...fresh, ...changed].any((e) => saved.hasMatch(e.displayName))) {
        return null;
      }
      // שני רישומים מעודכנים הם עמימות גם אם אחד נולד והשני השתנה.
      final identityHints = [
        for (final hint in hints)
          if (!_ecosystemToken.hasMatch(hint)) hint,
      ];
      final matches = [...fresh, ...changed].where((entry) {
        final name = normalize(entry.displayName);
        return identityHints.any((hint) => _matchesHint(name, hint));
      }).toList();
      return matches.isNotEmpty &&
              _distinctApps(matches) == 1 &&
              identity.hasMatch(matches.first.displayName.trim())
          ? matches.first
          : null;
    } catch (_) {
      return null;
    }
  }

  // רק זנב גרסה/אריזה מוסר; מילים מתוך שם מוצר מורכב אינן זהויות נפרדות.
  static String _installerProductName(String fileName) {
    final parts = p
        .basenameWithoutExtension(fileName)
        .toLowerCase()
        .split(_separators)
        .where((part) => part.isNotEmpty)
        .toList();
    final versionPart = RegExp(r'^v?\d+$');
    while (parts.isNotEmpty &&
        (versionPart.hasMatch(parts.last) ||
            _noiseTokens.contains(parts.last) ||
            _installerNoiseTokens.contains(parts.last))) {
      parts.removeLast();
    }
    return parts.join(' ');
  }

  static bool _patternUnrelatedToApp(String? pattern, List<String> hints) {
    if (pattern == null || !pattern.startsWith('^') || hints.isEmpty) {
      return false;
    }
    final body =
        pattern.substring(1).replaceFirst(RegExp(r'\(\?!\[[^\]]*\]\)$'), '');
    final bare = body.replaceAll(RegExp(r'\\.'), '');
    if (bare.isEmpty || bare.contains(RegExp(r'[()|\[\]*+?{}^$]'))) {
      return false;
    }
    final name = normalize(
      body.replaceAllMapped(RegExp(r'\\(.)'), (m) => m[1]!),
    );
    if (name.isEmpty) return false;
    return !hints.any((hint) => _matchesHint(name, hint));
  }

  Future<UninstallEntry?> _awaitFreshEntry(
    List<UninstallEntry> before,
    List<String> hints,
  ) async {
    final lookup = lookupUninstallEntries;
    if (lookup == null) return null;

    var waited = Duration.zero;
    var delay = firstPollDelay;

    while (true) {
      final List<UninstallEntry> now;
      try {
        now = await lookup();
      } catch (_) {
        return null;
      }
      final (fresh, changed) = _diff(now, before);
      final born = _matchBorn(fresh, hints);
      if (born != null) return born;
      final tentative = _pickWeak(now, fresh, changed, hints);

      if (tentative != null && waited >= settle) return tentative;
      if (waited >= timeout) return tentative;
      await _delay(delay);
      waited += delay;
      final doubled = delay * 2;
      delay = doubled > maxPollDelay ? maxPollDelay : doubled;
    }
  }

  Future<void> _delay(Duration duration) =>
      (_sleep ?? Future<void>.delayed)(duration);

  Future<(String?, bool)> _exeIn(String dir, List<String> hints) async {
    final lookup = lookupExe;
    if (lookup == null) return (null, false);
    try {
      final path = await lookup(dir, hints);
      return (path == null ? null : p.basename(path), true);
    } catch (_) {
      return (null, false);
    }
  }

  static UninstallEntry? pickEntry(
    List<UninstallEntry> now,
    List<UninstallEntry> before,
    List<String> hints,
  ) {
    if (now.isEmpty) return null;
    final (fresh, changed) = _diff(now, before);
    return _matchBorn(fresh, hints) ?? _pickWeak(now, fresh, changed, hints);
  }

  static (List<UninstallEntry>, List<UninstallEntry>) _diff(
    List<UninstallEntry> now,
    List<UninstallEntry> before,
  ) {
    final previous = {
      for (final entry in before) entry.keyName.toLowerCase(): entry,
    };

    final fresh = <UninstallEntry>[];
    final changed = <UninstallEntry>[];
    for (final entry in now) {
      final was = previous[entry.keyName.toLowerCase()];
      if (was == null) {
        fresh.add(entry);
      } else if (was.displayName != entry.displayName ||
          was.installDir != entry.installDir) {
        changed.add(entry);
      }
    }
    return (fresh, changed);
  }

  /// שתי השכבות החלשות (השתנה / קיים) לא בוחרות כשהרמז המכריע תופס כמה
  /// רישומים: התאמה עמומה אינה נבחרת אוטומטית. מפתח שנולד אינו עובר כאן.
  static UninstallEntry? _pickWeak(
    List<UninstallEntry> now,
    List<UninstallEntry> fresh,
    List<UninstallEntry> changed,
    List<String> hints,
  ) {
    final matches = _hintMatchesWeak(now, changed, hints);
    if (matches.isNotEmpty) {
      return _distinctApps(matches) == 1 ? matches.first : null;
    }
    final identityHints = _identityHints(hints);
    final changedByKey = _keyMatches(changed, identityHints);
    if (changedByKey.isNotEmpty) {
      return _distinctApps(changedByKey) == 1 ? changedByKey.first : null;
    }
    // מפתח של רישום שלא זז חלש מרישום שנולד זה עתה.
    if (fresh.length == 1) return fresh.single;
    final byKey = _keyMatches(now, identityHints);
    return byKey.isNotEmpty && _distinctApps(byKey) == 1 ? byKey.first : null;
  }

  static List<String> _identityHints(List<String> hints) => [
        for (final hint in hints)
          if (!_ecosystemToken.hasMatch(hint)) hint,
      ];

  static UninstallEntry? _matchBorn(
    List<UninstallEntry> fresh,
    List<String> hints,
  ) =>
      _matchByHints(fresh, hints) ??
      _keyMatches(fresh, _identityHints(hints)).firstOrNull;

  // DisplayName עברי אינו חולק מילה עם שם ריפו לועזי; שם המפתח בדרך כלל כן.
  // רק בשם בלי אותיות לטיניות, אחרת המפתח "Notepad++" נתפס ל-NotepadNext.
  static List<UninstallEntry> _keyMatches(
    List<UninstallEntry> candidates,
    List<String> hints,
  ) {
    final ordered = [...hints]..sort((a, b) => b.length.compareTo(a.length));
    for (final hint in ordered) {
      final matches = [
        for (final entry in candidates)
          if (_keyMatchesHint(entry, hint)) entry,
      ];
      if (matches.isNotEmpty) return matches;
    }
    return const [];
  }

  static bool _keyMatchesHint(UninstallEntry entry, String hint) {
    if (_latinLetter.hasMatch(entry.displayName)) return false;
    final key = normalize(entry.keyName.replaceFirst(_innoKeySuffix, ''));
    return !_ecosystemToken.hasMatch(key) && _namePrefixesHint(key, hint);
  }

  static final RegExp _latinLetter = RegExp('[A-Za-z]');
  static final RegExp _innoKeySuffix = RegExp(r'_is1$', caseSensitive: false);

  static List<UninstallEntry> _hintMatchesWeak(
    List<UninstallEntry> now,
    List<UninstallEntry> changed,
    List<String> hints,
  ) {
    // "אוצריא" אינה זהות בשכבות החלשות; מפתח שנולד כן מקבל אותה כרמז.
    final identityHints = _identityHints(hints);
    for (final layer in [changed, now]) {
      final matches = _hintMatches(layer, identityHints);
      if (matches.isNotEmpty) return matches;
    }
    return const [];
  }

  // אותה תוכנה תחת שני מפתחות (תצוגות 32/64 של MSI) אינה עמימות.
  static int _distinctApps(List<UninstallEntry> entries) => {
        for (final e in entries)
          '${normalize(e.displayName)}|${e.installDir?.toLowerCase()}',
      }.length;

  static UninstallEntry? _matchByHints(
    List<UninstallEntry> candidates,
    List<String> hints,
  ) =>
      _hintMatches(candidates, hints).firstOrNull;

  /// כל הרישומים שתואמים לרמז הארוך ביותר שתפס משהו, לפי סדר הרשימה.
  static List<UninstallEntry> _hintMatches(
    List<UninstallEntry> candidates,
    List<String> hints,
  ) {
    if (candidates.isEmpty) return const [];
    final ordered = [...hints]..sort((a, b) => b.length.compareTo(a.length));

    for (final hint in ordered) {
      final matches = [
        for (final entry in candidates)
          if (_matchesHint(normalize(entry.displayName), hint)) entry,
      ];
      if (matches.isNotEmpty) return matches;
    }
    return const [];
  }

  static bool _matchesHint(String name, String hint) =>
      name.isNotEmpty && (name.contains(hint) || _namePrefixesHint(name, hint));

  static bool _namePrefixesHint(String name, String hint) =>
      name.length >= _minTokenLength &&
      name.length * 2 > hint.length &&
      hint.startsWith(name);

  /// הרמזים שמזהים את התוכנה בטקסט חופשי: השם שהמשתמש נתן לה, שם הריפו, וגם
  /// שם קובץ ההתקנה — `MyApp-Setup-1.4.2.exe` מזכיר את `MyApp` גם כשהמשתמש
  /// קרא לתוכנה בעברית.
  ///
  /// מקבל מחרוזות ולא [AppDescriptor], כדי שגם הטופס יוכל לבנות את אותם
  /// רמזים בזמן שהמשתמש מקליד — לפני שיש רשומה בכלל.
  static List<String> nameHintsFor({
    required String name,
    String? repo,
    String? installerFileName,
  }) {
    final tokens = <String>{
      ..._tokensOf(name),
      if (repo != null) ..._tokensOf(repo),
      if (installerFileName != null)
        ..._tokensOf(p.basenameWithoutExtension(installerFileName))
            .where((token) => !_installerNoiseTokens.contains(token)),
    };
    return tokens.toList(growable: false);
  }

  /// אורך מינימלי לטוקן שנחשב עדות. `My` או `7z` היו תופסים חצי מהרג'יסטרי.
  static const int _minTokenLength = 3;

  // ארכיטקטורה ומילות התקנה אינן זהות תוכנה: x64 לבדו מתאים גם לספרייה נלווית.
  static const Set<String> _noiseTokens = {
    'x64',
    'x86',
    'win32',
    'win64',
    'amd64',
    'arm64',
    'setup',
    'install',
    'installer',
    'portable',
    'exe',
    'msi',
    'zip',
  };

  // בשם המתקין אלה פרטי פלטפורמה ואריזה; בשם התוכנה או הריפו הם עשויים לזהות אותה.
  static const Set<String> _installerNoiseTokens = {'windows', 'nsis'};

  /// "אוצריא" / "otzaria", גם עם קידומות עבריות (ל, ש, ה, ו, ב, מ, כ): כמעט
  /// כל תוכנה כאן היא "לאוצריא", ולכן זו אינה זהות ("שלאוצריא" מכיל "לאוצריא").
  static final RegExp _ecosystemToken =
      RegExp(r'^[לשהובמכ]{0,3}(?:otzaria|אוצריא)$', unicode: true);

  /// כל מה שאינו אות או ספרה, בכל שפה.
  ///
  /// דרך `\p{L}` ולא דרך טווח `a-z` ועוד טווח לעברית: שם התוכנה נכתב בעברית
  /// לא פחות מבאנגלית, וטווח שנשמט בו סוף הבלוק היה הופך כל אות עברית
  /// למפריד — כלומר שם עברי היה מתנרמל למחרוזת ריקה ומפסיק לזהות בשקט.
  static final RegExp _separators = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

  static final RegExp _digitsOnly = RegExp(r'^\d+$');

  /// מפרק שם לטוקנים שאפשר להשוות: מפרידים נחתכים, ומספרי גרסה נזרקים.
  static List<String> _tokensOf(String raw) {
    final parts = raw.toLowerCase().split(_separators);
    return [
      for (final part in parts)
        if (part.length >= _minTokenLength &&
            !_digitsOnly.hasMatch(part) &&
            !_noiseTokens.contains(part))
          part,
    ];
  }

  /// אותו נירמול שעברו הטוקנים, כדי שההשוואה תהיה בין שווים: `MyApp Pro 1.4`
  /// הופך ל-`myapppro14`, ולכן הוא מכיל את הטוקן `myapp`.
  static String normalize(String text) =>
      text.toLowerCase().replaceAll(_separators, '');

  static bool _isBlank(String? value) => value == null || value.isEmpty;
}
