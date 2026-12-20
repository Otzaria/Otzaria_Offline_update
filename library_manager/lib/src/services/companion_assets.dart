import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// הקבצים הנלווים שאפשר לעדכן מהמראה גם כאשר מסד הספרים כבר מעודכן.
enum CompanionAsset { talmud, catalog, dictionary, biographies, biographyLinks }

/// נכס של release כפי ש-GitHub מדווח עליו; מטא-נתונים בלבד, בלי קובץ בכונן.
class CompanionReleaseAsset {
  const CompanionReleaseAsset({
    required this.name,
    required this.size,
    this.sha256,
  });

  final String name;
  final int size;
  final String? sha256;

  Map<String, dynamic> toJson() => {
    'name': name,
    'size': size,
    if (sha256 != null) 'sha256': sha256,
  };

  static CompanionReleaseAsset? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final name = json['name'];
    if (name is! String || name.isEmpty) return null;
    final hash = json['sha256'];
    return CompanionReleaseAsset(
      name: name,
      size: (json['size'] as num?)?.toInt() ?? 0,
      sha256: hash is String ? hash : null,
    );
  }
}

/// release מההיסטוריה של מאגר נלווה: אוצריא משייכת אליו את ה-digest של מה
/// שמותקן אצלה, כדי להוכיח שהוא ישן מהכונן.
class CompanionReleaseRecord {
  const CompanionReleaseRecord({
    required this.tag,
    required this.prerelease,
    required this.assets,
    this.publishedAt,
  });

  final String tag;
  final bool prerelease;

  /// `published_at` כפי ש-GitHub החזיר אותו.
  final String? publishedAt;
  final List<CompanionReleaseAsset> assets;

  Map<String, dynamic> toJson() => {
    'tag': tag,
    if (prerelease) 'prerelease': true,
    if (publishedAt != null) 'publishedAt': publishedAt,
    'assets': [for (final a in assets) a.toJson()],
  };

  static CompanionReleaseRecord? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final tag = json['tag'];
    if (tag is! String || tag.isEmpty) return null;
    final at = json['publishedAt'];
    final assets = json['assets'];
    return CompanionReleaseRecord(
      tag: tag,
      prerelease: json['prerelease'] == true,
      publishedAt: at is String && DateTime.tryParse(at) != null ? at : null,
      assets: [
        if (assets is List)
          ...assets.map(CompanionReleaseAsset.fromJson).nonNulls,
      ],
    );
  }
}

/// רשומה אחת ב-`companions.json` של המראה: הקובץ שהורד ומה שמזהה את
/// הגרסה שלו. [version] הוא מספר גרסת הקטלוג או זמן שינוי מפת המחברים.
class CompanionMirrorEntry {
  const CompanionMirrorEntry({
    required this.fileName,
    required this.size,
    this.tag,
    this.sha256,
    this.version,
    this.previousBlobSha1,
    this.compressed = false,
    this.assetName,
    this.publishedAt,
    this.history = const [],
    this.historyChecked = false,
  });

  final String fileName;
  final int size;
  final String? tag;
  final String? sha256;
  final int? version;

  /// Git blob ID of the preceding author map, for app caches with no marker.
  final String? previousBlobSha1;

  /// `true` כשהקובץ במראה דחוס ב-zstd ויש לחלץ אותו בהתקנה.
  final bool compressed;

  /// שם הנכס ב-release כשהוא שונה מ-[fileName] (המילון: `lexical-v2.db`).
  final String? assetName;

  /// `published_at` של ה-release, כפי ש-GitHub החזיר אותו.
  final String? publishedAt;

  /// ה-releases האחרונים של המאגר, מהחדש לישן, כפי שנמשכו בהכנה; ריק כשלא
  /// נמשכו. הם מטא-נתונים: הקובץ היחיד בכונן הוא של [tag].
  final List<CompanionReleaseRecord> history;

  /// The list of releases was read for this [tag]: no request is needed again.
  final bool historyChecked;

  /// הערך שנכתב לסימון הגרסה אצל אוצריא — digest אם יש, אחרת התג. זהה
  /// לכלל ב-`CompanionAssetsService._ensureTalmud`.
  String? get versionMarker => sha256 ?? tag;

  Map<String, dynamic> toJson() => {
    'fileName': fileName,
    'size': size,
    if (tag != null) 'tag': tag,
    if (sha256 != null) 'sha256': sha256,
    if (version != null) 'version': version,
    if (previousBlobSha1 != null) 'previousBlobSha1': previousBlobSha1,
    if (compressed) 'compressed': true,
    if (assetName != null) 'assetName': assetName,
    if (publishedAt != null) 'publishedAt': publishedAt,
    if (history.isNotEmpty) 'history': [for (final r in history) r.toJson()],
    if (historyChecked) 'historyChecked': true,
  };

  CompanionMirrorEntry withHistory(
    List<CompanionReleaseRecord> value, {
    bool checked = false,
  }) => CompanionMirrorEntry(
    fileName: fileName,
    size: size,
    tag: tag,
    sha256: sha256,
    version: version,
    previousBlobSha1: previousBlobSha1,
    compressed: compressed,
    assetName: assetName,
    publishedAt: publishedAt,
    history: value,
    historyChecked: checked,
  );

  factory CompanionMirrorEntry.fromJson(Map<String, dynamic> json) {
    return CompanionMirrorEntry(
      fileName: (json['fileName'] as String?) ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
      tag: json['tag'] as String?,
      sha256: json['sha256'] as String?,
      version: (json['version'] as num?)?.toInt(),
      previousBlobSha1: json['previousBlobSha1'] as String?,
      compressed: (json['compressed'] as bool?) ?? false,
      assetName: json['assetName'] as String?,
      publishedAt: json['publishedAt'] as String?,
      history: switch (json['history']) {
        final List<dynamic> raw => [
          ...raw.map(CompanionReleaseRecord.fromJson).nonNulls,
        ],
        _ => const [],
      },
      historyChecked: json['historyChecked'] == true,
    );
  }
}

/// תוכן `companions.json` — מה שיושב במראה ומוכן להתקנה במחשב הלא-מקוון.
class CompanionMirrorManifest {
  const CompanionMirrorManifest({required this.entries, this.exportedAt});

  static const String fileName = 'companions.json';
  static const int formatVersion = 1;

  final Map<CompanionAsset, CompanionMirrorEntry> entries;
  final DateTime? exportedAt;

  bool get isEmpty => entries.isEmpty;

  Map<String, dynamic> toJson() => {
    'formatVersion': formatVersion,
    'exportedAt': (exportedAt ?? DateTime.now()).toIso8601String(),
    for (final e in entries.entries) e.key.name: e.value.toJson(),
  };

  factory CompanionMirrorManifest.fromJson(Map<String, dynamic> json) {
    final entries = <CompanionAsset, CompanionMirrorEntry>{};
    for (final asset in CompanionAsset.values) {
      final raw = json[asset.name];
      if (raw is Map<String, dynamic>) {
        entries[asset] = CompanionMirrorEntry.fromJson(raw);
      }
    }
    return CompanionMirrorManifest(
      entries: entries,
      exportedAt: DateTime.tryParse((json['exportedAt'] as String?) ?? ''),
    );
  }

  /// קורא את המניפסט מתיקיית המראה, או `null` אם עוד לא בוצעה הורדה (או
  /// שהקובץ פגום — מצב שקול ל"אין מראה", לא שגיאה חוסמת).
  static Future<CompanionMirrorManifest?> load(String mirrorDir) async {
    final file = File(p.join(mirrorDir, fileName));
    if (!await file.exists()) return null;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      return CompanionMirrorManifest.fromJson(decoded);
    } catch (_) {
      return null;
    }
  }
}
