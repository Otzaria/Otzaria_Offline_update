import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import '../services/byte_size.dart';
import 'defender_models.dart';
import 'defender_online_client.dart';
import 'defender_signature.dart';

/// איזה קובץ ההורדה מביאה עכשיו.
enum DefenderPart { full, delta }

/// המראה של חתימות Defender (`mirror/defender/`). רק [sync] נוגעת ברשת;
/// [load] עונה מהדיסק.
class DefenderMirror {
  DefenderMirror({
    required this.defenderDir,
    http.Client? httpClient,
    DefenderOnlineClient? online,
    DefenderVerifier? verifier,
    DateTime Function()? clock,
    this.connectTimeout = const Duration(seconds: 20),
    this.stallTimeout = const Duration(seconds: 30),
  })  : _httpClient = httpClient ?? http.Client(),
        _online = online ?? DefenderOnlineClient(httpClient: httpClient),
        _verifier = verifier ?? DefenderVerifier(),
        _clock = clock ?? DateTime.now;

  /// `<dataDir>/mirror/defender` — נוסע עם התוכנה על הכונן הנייד.
  final String defenderDir;

  Duration connectTimeout;
  Duration stallTimeout;

  final http.Client _httpClient;
  final DefenderOnlineClient _online;
  final DefenderVerifier _verifier;
  final DateTime Function() _clock;

  String get _metadataPath => p.join(defenderDir, DefenderMetadata.fileName);

  /// המטא-דאטה, כשהיא קיימת — רק עם קבצים שיושבים בכונן בגודל הרשום.
  Future<DefenderMetadata?> load() async {
    final String text;
    try {
      text = await File(_metadataPath).readAsString();
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
    final parsed = DefenderMetadata.parse(text, defenderDir);
    if (parsed == null) return null;
    final sizes = <String, int>{};
    for (final path in _filePaths(parsed)) {
      try {
        sizes[path] = await File(path).length();
      } on FileSystemException {
        continue;
      }
    }
    return _withPresentFiles(parsed, sizes);
  }

  Iterable<String> _filePaths(DefenderMetadata parsed) sync* {
    for (final package in parsed.packages.values) {
      final full = package.pathIn(defenderDir);
      if (full != null) yield full;
      final delta = package.delta?.pathIn(defenderDir);
      if (delta != null) yield delta;
    }
  }

  /// חבילה בלי הקובץ המלא נשמטת; עדכון יומי שקובצו חסר נשמט לבדו.
  DefenderMetadata _withPresentFiles(
    DefenderMetadata parsed,
    Map<String, int> sizes,
  ) {
    final packages = <DefenderArch, DefenderPackage>{};
    for (final entry in parsed.packages.entries) {
      final package = entry.value;
      if (sizes[package.pathIn(defenderDir)] != package.sizeBytes) continue;
      final delta = package.delta;
      final deltaPresent =
          delta != null && sizes[delta.pathIn(defenderDir)] == delta.sizeBytes;
      packages[entry.key] = deltaPresent || delta == null
          ? package
          : package.copyWith(clearDelta: true);
    }
    return parsed.copyWith(packages: packages);
  }

  /// בדיקה מקומית בלבד: חבילה מלאה חסרה, או שהבדיקה מול מיקרוסופט לא נעשתה
  /// היום (יום קלנדרי מקומי).
  static bool isDue({
    required DefenderMetadata? metadata,
    required Set<DefenderArch> archs,
    required DateTime now,
  }) {
    if (metadata == null) return true;
    if (archs.any((arch) => !metadata.packages.containsKey(arch))) return true;
    final checked = metadata.checkedAt;
    return checked == null || calendarDaysBetween(checked, now) != 0;
  }

  /// ימי קלנדר מקומיים מ-[from] עד [to]; שלילי כש-[from] בעתיד.
  static int calendarDaysBetween(DateTime from, DateTime to) {
    final a = from.toLocal();
    final b = to.toLocal();
    return DateTime.utc(b.year, b.month, b.day)
        .difference(DateTime.utc(a.year, a.month, a.day))
        .inDays;
  }

  /// אפשר שההורדה תביא חבילה מלאה: אין כזו, או שהמרווח שבין הורדות מלאות
  /// עבר (רק אז בסיס או מנוע חדשים מצדיקים אותה).
  static bool mayDownloadFull(
    DefenderPackage? package,
    int refreshDays,
    DateTime now,
  ) =>
      package == null ||
      calendarDaysBetween(package.downloadedAt, now) >= refreshDays;

  /// מביא לכל ארכיטקטורה ב-[archs] חבילה מלאה ועדכון יומי, ומוחק את השאר.
  /// כשל באחת לא מקדם `checkedAt` ונזרק בסוף; ביטול ומלא-כונן עוצרים מיד.
  Future<void> sync({
    required Set<DefenderArch> archs,
    required int refreshDays,
    required bool Function() isCancelled,
    void Function(DefenderArch arch)? onResolving,
    void Function(DefenderArch arch, DefenderPart part)? onDownloading,
    void Function(DefenderArch arch, int received, int total)? onProgress,
  }) async {
    var metadata = await load() ?? const DefenderMetadata();
    final selected = [
      for (final arch in DefenderArch.values)
        if (archs.contains(arch)) arch,
    ];

    final unselected = [
      for (final arch in DefenderArch.values)
        if (!archs.contains(arch)) arch,
    ];
    if (unselected.any(metadata.packages.containsKey)) {
      metadata = metadata.copyWith(
        packages: {
          for (final entry in metadata.packages.entries)
            if (archs.contains(entry.key)) entry.key: entry.value,
        },
      );
      await metadata.write(defenderDir);
    }
    for (final arch in unselected) {
      await _deleteDir(_archDir(arch));
    }

    Object? firstError;
    StackTrace? firstStack;
    for (final arch in selected) {
      _checkCancelled(isCancelled);
      try {
        metadata = await _syncArch(
          arch,
          metadata,
          refreshDays: refreshDays,
          isCancelled: isCancelled,
          onResolving: onResolving,
          onDownloading: onDownloading,
          onProgress: onProgress,
        );
      } on DefenderCancelled {
        rethrow;
      } on StorageFullException {
        rethrow;
      } catch (error, stack) {
        _checkCancelled(isCancelled);
        firstError ??= error;
        firstStack ??= stack;
      }
    }

    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStack!);
    }
    await metadata.copyWith(checkedAt: _clock()).write(defenderDir);
  }

  Future<DefenderMetadata> _syncArch(
    DefenderArch arch,
    DefenderMetadata metadata, {
    required int refreshDays,
    required bool Function() isCancelled,
    void Function(DefenderArch arch)? onResolving,
    void Function(DefenderArch arch, DefenderPart part)? onDownloading,
    void Function(DefenderArch arch, int received, int total)? onProgress,
  }) async {
    onResolving?.call(arch);
    final latest = await _online.resolveLatest(arch, isCancelled: isCancelled);
    _checkCancelled(isCancelled);

    var package = metadata.packages[arch];
    final fullDownloaded = package == null ||
        (supersedes(latest, package) &&
            DefenderMirror.mayDownloadFull(package, refreshDays, _clock()));
    if (fullDownloaded) {
      onDownloading?.call(arch, DefenderPart.full);
      package = await _downloadFull(arch, latest, isCancelled, onProgress);
      metadata = _with(metadata, arch, package);
      await metadata.write(defenderDir);
      await _pruneOtherVersions(arch, {package.version});
    }

    final delta = await _online.resolveDelta(
      arch,
      baseVersion: package.baseVersion,
      engineVersion: package.engineVersion,
      isCancelled: isCancelled,
    );
    _checkCancelled(isCancelled);
    final current = package.delta;
    if (delta == null) {
      package = package.copyWith(deltaFrozen: !fullDownloaded);
    } else if (compareDefenderVersions(delta.version, package.version) > 0 &&
        (current == null ||
            compareDefenderVersions(delta.version, current.version) > 0)) {
      onDownloading?.call(arch, DefenderPart.delta);
      final downloaded = await _downloadDelta(
        arch,
        delta,
        isCancelled,
        onProgress,
      );
      package = package.copyWith(delta: downloaded, deltaFrozen: false);
    } else {
      package = package.copyWith(deltaFrozen: false);
    }
    metadata = _with(metadata, arch, package);
    await metadata.write(defenderDir);
    await _pruneOtherVersions(arch, {
      package.version,
      if (package.delta case final d?) d.version,
    });
    return metadata;
  }

  /// בסיס או מנוע חדשים יותר — לא רק שונים: שרת הפצה שמחזיר רגע תשובה
  /// ישנה לא יחליף בכונן חבילה חדשה בישנה.
  static bool supersedes(DefenderLatest latest, DefenderPackage package) {
    if (compareDefenderVersions(latest.version, package.version) < 0) {
      return false;
    }
    final baseNewer = compareDefenderVersions(
          defenderBaseOf(latest.version),
          package.baseVersion,
        ) >
        0;
    final engine = latest.engineVersion;
    final current = package.engineVersion;
    final engineNewer = engine != null &&
        (current == null || compareDefenderVersions(engine, current) > 0);
    return baseNewer || engineNewer;
  }

  static DefenderMetadata _with(
    DefenderMetadata metadata,
    DefenderArch arch,
    DefenderPackage package,
  ) =>
      metadata.copyWith(packages: {...metadata.packages, arch: package});

  Future<DefenderPackage> _downloadFull(
    DefenderArch arch,
    DefenderLatest latest,
    bool Function() isCancelled,
    void Function(DefenderArch arch, int received, int total)? onProgress,
  ) async {
    final relative = DefenderPackage.relativeFile(arch, latest.version);
    final (size, sha, signedAt) = await _download(
      arch,
      latest.url,
      relative,
      'mpam-fe.exe',
      latest.version,
      isCancelled,
      onProgress,
    );
    return DefenderPackage(
      arch: arch,
      version: latest.version,
      engineVersion: latest.engineVersion,
      file: relative,
      sizeBytes: size,
      sha256: sha,
      downloadedAt: _clock().toUtc(),
      signedAt: signedAt,
    );
  }

  Future<DefenderDelta> _downloadDelta(
    DefenderArch arch,
    DefenderDeltaLatest latest,
    bool Function() isCancelled,
    void Function(DefenderArch arch, int received, int total)? onProgress,
  ) async {
    final relative = DefenderDelta.relativeFile(arch, latest.version);
    final (size, sha, signedAt) = await _download(
      arch,
      latest.url,
      relative,
      'mpam-d.exe',
      latest.version,
      isCancelled,
      onProgress,
    );
    return DefenderDelta(
      version: latest.version,
      file: relative,
      sizeBytes: size,
      sha256: sha,
      downloadedAt: _clock().toUtc(),
      signedAt: signedAt,
    );
  }

  Future<(int, String, DateTime?)> _download(
    DefenderArch arch,
    Uri url,
    String relative,
    String fileName,
    String version,
    bool Function() isCancelled,
    void Function(DefenderArch arch, int received, int total)? onProgress,
  ) async {
    final t = AppL10n.strings.defender;
    if (!DefenderOnlineClient.isMicrosoftHost(url)) {
      throw DefenderException(t.untrustedHost(url.host));
    }
    final destination = DefenderPackage.resolveInside(defenderDir, relative)!;
    // אותה גרסה עם מנוע חדש: הקובץ התקין שבכונן מוחלף רק אחרי שהחדש נבדק.
    final next = '$destination.next';
    final target = await File(destination).exists() ? next : destination;
    if (target == destination) {
      for (final leftover in [next, '$next.part', '$next.resume']) {
        await _deleteFile(leftover);
      }
    }
    var reportedTotal = false;
    final result = await downloadFile(
      client: _httpClient,
      url: '$url',
      destinationPath: target,
      connectTimeout: connectTimeout,
      stallTimeout: stallTimeout,
      onProgress: (received, total) {
        if (total > 0) reportedTotal = true;
        onProgress?.call(arch, received, total);
      },
      checkCancelled: () => _checkCancelled(isCancelled),
      keepPartialOnCancel: true,
      calculateSha256: true,
      statusError: (status) => DefenderException(t.downloadStatus(status)),
      sizeError: (actual, expected) => DefenderException(
        t.downloadSizeMismatch(formatBytes(actual), formatBytes(expected)),
      ),
    );
    final sha = result.sha256;
    if (sha == null) {
      await _deleteFile(target);
      throw DefenderException(t.downloadNoChecksum);
    }
    // כאן עוד יש אינטרנט; במחשב המנותק כבר מאוחר להוריד מחדש.
    final check = await _verifier.check(
      target,
      fileName: fileName,
      version: version,
      strict: false,
    );
    if (check.failure case final rejected?) {
      await _deleteFile(target);
      throw DefenderException(t.downloadRejected(rejected));
    }
    if (target != destination) await File(target).rename(destination);
    if (!reportedTotal) onProgress?.call(arch, result.size, result.size);
    return (result.size, sha, check.signedAt);
  }

  /// מוחק את כל מה ש-Defender תפס בכונן, כולל המטא-דאטה.
  Future<void> remove() async {
    final dir = Directory(defenderDir);
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  String _archDir(DefenderArch arch) =>
      p.join(defenderDir, 'files', arch.folderName);

  Future<void> _pruneOtherVersions(DefenderArch arch, Set<String> keep) async {
    final dir = Directory(_archDir(arch));
    if (!await dir.exists()) return;
    try {
      await for (final entry in dir.list()) {
        if (keep.contains(p.basename(entry.path))) continue;
        await entry.delete(recursive: true);
      }
    } on FileSystemException {
      // נעול (אנטי-וירוס) — יימחק בסנכרון הבא.
    }
  }

  static void _checkCancelled(bool Function() isCancelled) {
    if (isCancelled()) throw const DefenderCancelled();
  }

  static Future<void> _deleteDir(String path) async {
    try {
      final dir = Directory(path);
      if (await dir.exists()) await dir.delete(recursive: true);
    } on FileSystemException {
      // יימחק בפעם הבאה.
    }
  }

  static Future<void> _deleteFile(String path) async {
    try {
      await File(path).delete();
    } on FileSystemException {
      // כבר איננו.
    }
  }

  void dispose() {
    _online.dispose();
    _httpClient.close();
  }
}
