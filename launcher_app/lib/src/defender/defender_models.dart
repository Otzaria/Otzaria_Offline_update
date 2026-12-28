import 'dart:convert';
import 'dart:io';

import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart'
    show Sha256Stream;

/// הארכיטקטורה של חבילת חתימות: ערך `arch` בקישור של מיקרוסופט ושם התיקייה
/// בכונן.
enum DefenderArch {
  x64('x64'),
  arm64('arm64');

  const DefenderArch(this.fwlinkArch);

  final String fwlinkArch;

  String get folderName => name;

  static DefenderArch? tryParse(String? value) {
    for (final arch in values) {
      if (arch.name == value) return arch;
    }
    return null;
  }
}

/// שגיאה עם הודעה מוכנה למשתמש.
class DefenderException implements Exception {
  const DefenderException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// ההורדה נעצרה לבקשת המשתמש; הקובץ החלקי נשמר להמשך.
class DefenderCancelled implements Exception {
  const DefenderCancelled();
}

/// השוואה מספרית של גרסאות מנוקדות (`1.465.64.0`); קטע חסר נחשב 0.
int compareDefenderVersions(String a, String b) {
  final left = _versionParts(a);
  final right = _versionParts(b);
  for (var i = 0; i < left.length || i < right.length; i++) {
    final l = i < left.length ? left[i] : 0;
    final r = i < right.length ? right[i] : 0;
    if (l != r) return l < r ? -1 : 1;
  }
  return 0;
}

List<int> _versionParts(String version) => [
      for (final part in version.trim().split(RegExp(r'[.\-]')))
        int.tryParse(part) ?? 0,
    ];

final RegExp _dottedVersion = RegExp(r'^\d+(\.\d+){1,3}$');

bool isDefenderVersion(String? value) =>
    value != null && _dottedVersion.hasMatch(value);

Future<String> defenderSha256Of(String path) async {
  final hash = Sha256Stream();
  try {
    await for (final chunk in File(path).openRead()) {
      hash.add(chunk);
    }
    return hash.close();
  } finally {
    hash.dispose();
  }
}

/// `FILETIME` לתאריך UTC, או `null` כשהוא ריק או לא סביר.
DateTime? defenderFileTime(int ticks) {
  if (ticks <= 0) return null;
  final at = DateTime.utc(1601).add(Duration(microseconds: ticks ~/ 10));
  return at.year < 2000 || at.year > 2200 ? null : at;
}

DateTime? _dateOf(Object? json) =>
    json is String ? DateTime.tryParse(json) : null;

/// בסיס החתימות של גרסה: שני המספרים הראשונים (`1.465.64.0` → `1.465.0.0`).
String defenderBaseOf(String version) {
  final parts = _versionParts(version);
  final major = parts.isNotEmpty ? parts[0] : 0;
  final minor = parts.length > 1 ? parts[1] : 0;
  return '$major.$minor.0.0';
}

/// עדכון יומי קטן (`mpam-d.exe`) שחל על גבי החבילה המלאה שבכונן.
class DefenderDelta {
  const DefenderDelta({
    required this.version,
    required this.file,
    required this.sizeBytes,
    required this.sha256,
    required this.downloadedAt,
    this.signedAt,
  });

  final String version;

  /// נתיב יחסי לתיקיית Defender שבכונן, עם `/`.
  final String file;
  final int sizeBytes;
  final String sha256;
  final DateTime downloadedAt;

  /// מתי מיקרוסופט חתמה; `null` בכונן שהוכן בגרסה קודמת או לא ב-Windows.
  final DateTime? signedAt;

  static String relativeFile(DefenderArch arch, String version) =>
      'files/${arch.folderName}/$version/mpam-d.exe';

  Map<String, dynamic> toJson() => {
        'version': version,
        'file': file,
        'sizeBytes': sizeBytes,
        'sha256': sha256,
        'downloadedAt': downloadedAt.toUtc().toIso8601String(),
        if (signedAt != null) 'signedAt': signedAt!.toUtc().toIso8601String(),
      };

  static DefenderDelta? fromJson(Object? json, String defenderDir) {
    if (json is! Map<String, dynamic>) return null;
    final version = json['version'];
    final file = json['file'];
    final size = json['sizeBytes'];
    final sha = json['sha256'];
    if (!isDefenderVersion(version is String ? version : null) ||
        file is! String ||
        DefenderPackage.resolveInside(defenderDir, file) == null ||
        size is! int ||
        size <= 0 ||
        sha is! String ||
        sha.isEmpty) {
      return null;
    }
    final downloaded = json['downloadedAt'];
    return DefenderDelta(
      version: version as String,
      file: file,
      sizeBytes: size,
      sha256: sha.toLowerCase(),
      downloadedAt:
          (downloaded is String ? DateTime.tryParse(downloaded) : null) ??
              DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      signedAt: _dateOf(json['signedAt']),
    );
  }

  String? pathIn(String defenderDir) =>
      DefenderPackage.resolveInside(defenderDir, file);
}

/// החבילה המלאה שבכונן לארכיטקטורה אחת, ועליה העדכון היומי אם יש.
class DefenderPackage {
  const DefenderPackage({
    required this.arch,
    required this.version,
    required this.file,
    required this.sizeBytes,
    required this.sha256,
    required this.downloadedAt,
    this.engineVersion,
    this.signedAt,
    this.delta,
    this.deltaFrozen = false,
  });

  final DefenderArch arch;
  final String version;
  final String? engineVersion;

  /// נתיב יחסי לתיקיית Defender שבכונן, עם `/`.
  final String file;
  final int sizeBytes;
  final String sha256;
  final DateTime downloadedAt;

  /// ראו [DefenderDelta.signedAt].
  final DateTime? signedAt;

  /// העדכון היומי שחל על חבילה זו, או `null`.
  final DefenderDelta? delta;

  /// בסיס או מנוע חדשים יצאו, והעדכונים היומיים מושהים עד החבילה המלאה הבאה.
  final bool deltaFrozen;

  String get baseVersion => defenderBaseOf(version);

  /// הגרסה הגבוהה ביותר שהכונן מביא לארכיטקטורה הזו.
  String get newestVersion => delta?.version ?? version;

  DateTime? get newestSignedAt => delta?.signedAt ?? signedAt;

  DefenderPackage copyWith({
    DefenderDelta? delta,
    bool clearDelta = false,
    bool? deltaFrozen,
  }) =>
      DefenderPackage(
        arch: arch,
        version: version,
        engineVersion: engineVersion,
        file: file,
        sizeBytes: sizeBytes,
        sha256: sha256,
        downloadedAt: downloadedAt,
        signedAt: signedAt,
        delta: clearDelta ? null : delta ?? this.delta,
        deltaFrozen: deltaFrozen ?? this.deltaFrozen,
      );

  static String relativeFile(DefenderArch arch, String version) =>
      'files/${arch.folderName}/$version/mpam-fe.exe';

  Map<String, dynamic> toJson() => {
        'version': version,
        'engineVersion': engineVersion,
        'file': file,
        'sizeBytes': sizeBytes,
        'sha256': sha256,
        'downloadedAt': downloadedAt.toUtc().toIso8601String(),
        if (signedAt != null) 'signedAt': signedAt!.toUtc().toIso8601String(),
        'delta': delta?.toJson(),
        'deltaFrozen': deltaFrozen,
      };

  /// `null` על כל שדה חסר או פגום, כולל נתיב שיוצא מתיקיית Defender.
  static DefenderPackage? fromJson(
    DefenderArch arch,
    Object? json,
    String defenderDir,
  ) {
    if (json is! Map<String, dynamic>) return null;
    final version = json['version'];
    final file = json['file'];
    final size = json['sizeBytes'];
    final sha = json['sha256'];
    if (!isDefenderVersion(version is String ? version : null) ||
        file is! String ||
        resolveInside(defenderDir, file) == null ||
        size is! int ||
        size <= 0 ||
        sha is! String ||
        sha.isEmpty) {
      return null;
    }
    final engine = json['engineVersion'];
    final downloaded = json['downloadedAt'];
    return DefenderPackage(
      arch: arch,
      version: version as String,
      engineVersion: engine is String && engine.isNotEmpty ? engine : null,
      file: file,
      sizeBytes: size,
      sha256: sha.toLowerCase(),
      downloadedAt:
          (downloaded is String ? DateTime.tryParse(downloaded) : null) ??
              DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      signedAt: _dateOf(json['signedAt']),
      delta: DefenderDelta.fromJson(json['delta'], defenderDir),
      deltaFrozen: json['deltaFrozen'] == true,
    );
  }

  /// הנתיב המלא בדיסק, או `null` כשהנתיב היחסי בורח מ-[defenderDir].
  String? pathIn(String defenderDir) => resolveInside(defenderDir, file);

  /// נתיב יחסי הוא רק מה שנשאר בתוך התיקייה: בלי נתיב מוחלט, כונן ו-`..`.
  static String? resolveInside(String baseDir, String relative) {
    if (relative.isEmpty ||
        relative.startsWith('/') ||
        relative.startsWith(r'\') ||
        RegExp(r'^[A-Za-z]:').hasMatch(relative)) {
      return null;
    }
    final segments = relative.split(RegExp(r'[/\\]'));
    if (segments.any((s) => s.isEmpty || s == '..' || s == '.')) return null;
    final full = p.joinAll([baseDir, ...segments]);
    return p.isWithin(baseDir, full) ? full : null;
  }
}

/// `defender.json`: מתי נבדק לאחרונה, ואיזו חבילה יושבת בכונן לכל ארכיטקטורה.
class DefenderMetadata {
  const DefenderMetadata({this.checkedAt, this.packages = const {}});

  static const int schemaVersion = 2;
  static const String fileName = 'defender.json';

  final DateTime? checkedAt;
  final Map<DefenderArch, DefenderPackage> packages;

  DefenderMetadata copyWith({
    DateTime? checkedAt,
    Map<DefenderArch, DefenderPackage>? packages,
  }) =>
      DefenderMetadata(
        checkedAt: checkedAt ?? this.checkedAt,
        packages: packages ?? this.packages,
      );

  String toJsonString() => const JsonEncoder.withIndent('  ').convert({
        'schemaVersion': schemaVersion,
        'checkedAt': checkedAt?.toUtc().toIso8601String(),
        'packages': {
          for (final entry in packages.entries)
            entry.key.name: entry.value.toJson(),
        },
      });

  /// `null` כשהטקסט אינו מטא-דאטה תקין של גרסה מוכרת; חבילה פגומה נשמטת.
  static DefenderMetadata? parse(String text, String defenderDir) {
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic> ||
        decoded['schemaVersion'] != schemaVersion) {
      return null;
    }
    final checked = decoded['checkedAt'];
    final rawPackages = decoded['packages'];
    final packages = <DefenderArch, DefenderPackage>{};
    if (rawPackages is Map<String, dynamic>) {
      for (final entry in rawPackages.entries) {
        final arch = DefenderArch.tryParse(entry.key);
        if (arch == null) continue;
        final package =
            DefenderPackage.fromJson(arch, entry.value, defenderDir);
        if (package != null) packages[arch] = package;
      }
    }
    return DefenderMetadata(
      checkedAt: checked is String ? DateTime.tryParse(checked) : null,
      packages: packages,
    );
  }

  Future<void> write(String defenderDir) async {
    await Directory(defenderDir).create(recursive: true);
    await writeStringAtomically(
      p.join(defenderDir, fileName),
      toJsonString(),
    );
  }
}
