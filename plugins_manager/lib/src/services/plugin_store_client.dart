import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import '../models/store_plugin.dart';
import 'plugin_version_compare.dart';

typedef OfflinePluginCatalog = ({
  List<Map<String, dynamic>> plugins,
  Set<String> onlineOnlyIds,
  Map<String, Set<String>> onlineOnlyVersions,
});

/// שם ותוסף שהוסקו לנכס שירד.
class DownloadedAsset {
  const DownloadedAsset({
    required this.path,
    required this.ext,
    required this.size,
    this.originalName,
  });

  final String path;
  final String ext;
  final int size;
  final String? originalName;
}

/// לקוח ה-API הציבורי של חנות התוספים באתר אוצריא.
class PluginStoreClient {
  PluginStoreClient({
    String baseUrl = defaultBaseUrl,
    http.Client? client,
    this.timeout = const Duration(seconds: 20),
    this.stallTimeout = const Duration(seconds: 30),
  })  : baseUrl = _trimTrailingSlash(baseUrl),
        _client = client ?? http.Client();

  static const String defaultBaseUrl = 'https://otzaria.org';

  final String baseUrl;
  final http.Client _client;

  /// זמן קצוב לקבלת כותרות התשובה (ולקריאות ה-JSON הקטנות במלואן). בלעדיו
  /// סנכרון של עשרות נכסים היה יכול להיתקע לנצח על נכס בודד.
  Duration timeout;

  /// זמן קצוב ל**חוסר התקדמות** בגוף התשובה — מתאפס בכל מנת בייטים. קובץ
  /// תוסף שוקל עשרות MB, ודדליין יחיד על ההורדה כולה נכשל עליו בכל חיבור
  /// איטי גם כשהיא התקדמה יפה.
  Duration stallTimeout;

  /// שולף את רשימת התוספים המאושרים. זורק [PluginStoreException] על כל כשל
  /// — זה הכשל היחיד שכן צריך לעצור סנכרון (בלי רשימה אין מה לסנכרן).
  ///
  /// הרשימה מגיעה כשהיא כבר ממוינת: התוספים הנבחרים (`isPinned`) ראשונים
  /// בסדר האצירה של האתר, ואחריהם השאר מהחדש לישן. הסדר נשמר כמות שהוא.
  Future<List<Map<String, dynamic>>> fetchCatalog() async =>
      (await fetchCatalogSplit()).plugins;

  /// [fetchCatalog] ולצדו מזהי התוספים שאינם עובדים בלי רשת — הם אינם מגיעים
  /// לכונן, ולכן כל קורא רואה אתר בלעדיהם.
  Future<OfflinePluginCatalog> fetchCatalogSplit() async {
    final strings = AppL10n.strings.pluginsDomain;
    final decoded = await _getJson('/api/plugins', strings.whatPluginList);
    if (decoded is! List) {
      throw PluginStoreException(strings.responseNotPluginList);
    }
    final plugins = <Map<String, dynamic>>[];
    final onlineOnlyIds = <String>{};
    final onlineOnlyVersions = <String, Set<String>>{};
    for (final raw in decoded.whereType<Map>()) {
      final plugin = Map<String, dynamic>.from(raw);
      final id = plugin['id'];
      final latestOnline = _onlineOnly(plugin);
      final builds = plugin['versions'];
      final offline = <Map>[];
      final blocked = <String>{};
      if (builds is List) {
        for (final build in builds.whereType<Map>()) {
          final version = build['version'];
          if (version is! String || version.isEmpty) continue;
          if (_onlineOnly(build) ||
              (latestOnline &&
                  (build['isLatest'] == true ||
                      version == plugin['version']))) {
            blocked.add(version);
          } else {
            offline.add(build);
          }
        }
      }
      // מתקיני השירות באתר שייכים רק לבילד החי.
      if (latestOnline && (offline.isEmpty || plugin['hasService'] == true)) {
        if (id is String && StorePlugin.isValidId(id)) onlineOnlyIds.add(id);
        continue;
      }
      if (blocked.isNotEmpty) plugin['versions'] = offline;
      if (latestOnline) {
        final best = offline.reduce((a, b) => comparePluginVersions(
                    a['version'] as String, b['version'] as String) >=
                0
            ? a
            : b);
        for (final key in _selectedBuildFields) {
          plugin[key] = best[key];
        }
        if (raw['version'] case final String version) blocked.add(version);
      }
      if (id is String && blocked.isNotEmpty) onlineOnlyVersions[id] = blocked;
      plugins.add(plugin);
    }
    final visibleDirs = {
      for (final plugin in plugins)
        if (plugin['id'] case final String id) _directoryKey(id),
    };
    onlineOnlyIds.removeWhere((id) => visibleDirs.contains(_directoryKey(id)));
    return (
      plugins: plugins,
      onlineOnlyIds: onlineOnlyIds,
      onlineOnlyVersions: onlineOnlyVersions
    );
  }

  // כשאין סימון מפורש, נתוני אתר ישן ממשיכים לעבוד.
  static bool _onlineOnly(Map plugin) =>
      plugin['requiresNetwork'] == true && plugin['worksOffline'] == false;

  static String _directoryKey(String id) =>
      id.toLowerCase().replaceFirst(RegExp(r'\.+$'), '');

  static const _selectedBuildFields = [
    'version',
    'status',
    'compatibleWith',
    'maxAppVersion',
    'requiresNetwork',
    'worksOffline',
    'pluginFileSize',
    'downloadUrl',
    'supportsDirectInstall',
  ];

  /// שולף את דף הבית האצור של החנות — טקסטים, תוספים נבחרים וסיכומי
  /// הקטגוריות, הכול בקריאה אחת.
  Future<Map<String, dynamic>> fetchStoreHome() async => _asMap(
        await _getJson(
          '/api/plugins/store-home',
          AppL10n.strings.pluginsDomain.whatStoreStructure,
        ),
      );

  /// שולף דף קטגוריה שלם — כל התוספים המשובצים בה, בסדר שנקבע באתר.
  /// בלי `limit` האתר מחזיר את כל הרשימה, וזה מה שנדרש למראה.
  Future<Map<String, dynamic>> fetchCategory(String slug) async => _asMap(
        await _getJson(
          '/api/plugins/categories/${Uri.encodeComponent(slug)}',
          AppL10n.strings.pluginsDomain.whatCategory(slug),
        ),
      );

  /// פרטי השירות של תוסף. `null` = האתר אינו מכיר שירות לתוסף הזה (404) —
  /// מצב תקין, לא כשל.
  Future<Map<String, dynamic>?> fetchServiceInfo(String pluginId) async {
    final strings = AppL10n.strings.pluginsDomain;
    final what = strings.whatServiceInfo;
    late final http.Response response;
    try {
      response = await _client
          .get(Uri.parse(
              '$baseUrl/api/service-plugins/${Uri.encodeComponent(pluginId)}'))
          .timeout(timeout);
    } catch (e) {
      throw PluginStoreException(strings.siteUnreachable(describeError(e)));
    }
    if (isShabbatResponse(response.statusCode, response.bodyBytes)) {
      throw PluginStoreShabbatException(strings.siteClosedForShabbat);
    }
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      throw PluginStoreException(strings.loadFailed(what, response.statusCode));
    }
    try {
      return _asMap(jsonDecode(utf8.decode(response.bodyBytes)));
    } on FormatException {
      throw PluginStoreException(strings.responseNotJson(what));
    }
  }

  /// GET + פענוח JSON עם הודעות שגיאה למשתמש. [what] נכנס להודעה.
  Future<Object?> _getJson(String path, String what) async {
    final strings = AppL10n.strings.pluginsDomain;
    late final http.Response response;
    try {
      response = await _client.get(Uri.parse('$baseUrl$path')).timeout(timeout);
    } catch (e) {
      throw PluginStoreException(strings.siteUnreachable(describeError(e)));
    }
    if (isShabbatResponse(response.statusCode, response.bodyBytes)) {
      throw PluginStoreShabbatException(strings.siteClosedForShabbat);
    }
    if (response.statusCode != 200) {
      throw PluginStoreException(strings.loadFailed(what, response.statusCode));
    }
    try {
      return jsonDecode(utf8.decode(response.bodyBytes));
    } catch (_) {
      throw PluginStoreException(strings.responseNotJson(what));
    }
  }

  Future<bool> _isShabbat(String url) async {
    try {
      final response = await _client.get(Uri.parse(url)).timeout(timeout);
      return isShabbatResponse(response.statusCode, response.bodyBytes);
    } catch (_) {
      return false;
    }
  }

  static bool isShabbatResponse(int status, List<int> body) {
    if (status != 503) return false;
    try {
      final decoded = jsonDecode(utf8.decode(body));
      return decoded is Map && decoded['error'] == 'shabbat';
    } on FormatException {
      return false;
    }
  }

  static Map<String, dynamic> _asMap(Object? decoded) => decoded is Map
      ? Map<String, dynamic>.from(decoded)
      : throw PluginStoreException(
          AppL10n.strings.pluginsDomain.responseUnexpectedShape,
        );

  Future<DownloadedAsset> downloadAsset(
    String url,
    String destPathNoExt, {
    String? preferredExt,
    String? requiredExt,
    int? expectedSize,
    String? expectedSha256,
    void Function()? checkCancelled,
    void Function(int bytes)? onBytesReceived,
    FutureOr<String?> Function(String path)? rejection,
  }) async {
    final target = absolute(url);
    final targetUri = Uri.tryParse(target);
    final scheme = targetUri?.scheme.toLowerCase();
    final isLoopback = targetUri != null &&
        (targetUri.host == 'localhost' ||
            targetUri.host == '127.0.0.1' ||
            targetUri.host == '::1');
    if (scheme != 'https' && !(isLoopback && scheme == 'http')) {
      throw PluginStoreException(
        AppL10n.strings.pluginsDomain.responseUnexpectedShape,
      );
    }
    final stagingPath = '$destPathNoExt.download';
    final FileDownloadResult response;
    try {
      response = await downloadFile(
        client: _client,
        url: target,
        destinationPath: stagingPath,
        connectTimeout: timeout,
        stallTimeout: stallTimeout,
        expectedSize: expectedSize,
        checkCancelled: checkCancelled,
        onBytesReceived: onBytesReceived,
        keepPartialOnCancel: true,
        statusError: (status) => _HttpStatusException(
          AppL10n.strings.pluginsDomain.httpStatusFor(status, url),
          status,
        ),
        sizeError: (actual, expected) => PluginStoreException(
          AppL10n.strings.appDomain.installerSizeMismatch(actual, expected),
        ),
        calculateSha256: expectedSha256 != null,
      );
    } on _HttpStatusException catch (e) {
      if (e.status == 503 && await _isShabbat(target)) {
        throw PluginStoreShabbatException(
          AppL10n.strings.pluginsDomain.siteClosedForShabbat,
        );
      }
      rethrow;
    }
    if (expectedSha256 != null && response.sha256 != expectedSha256) {
      await File(stagingPath).delete();
      throw PluginStoreException(
        AppL10n.strings.pluginsDomain.downloadedFileHashMismatch,
      );
    }
    final rejected = await rejection?.call(stagingPath);
    if (rejected != null) {
      await File(stagingPath).delete();
      throw PluginStoreException(rejected);
    }

    final fromDisposition = parseContentDisposition(
      response.headers['content-disposition'],
    );
    final contentType =
        (response.headers['content-type'] ?? '').split(';').first.trim();

    var ext = preferredExt ?? '';
    String? originalName;
    if (fromDisposition != null) {
      final dispositionExt = fromDisposition.ext.toLowerCase();
      if (requiredExt != null || mediaExtensions.contains(dispositionExt)) {
        if (dispositionExt.isNotEmpty) ext = dispositionExt;
      } else if (extByContentType.containsKey(contentType)) {
        ext = extByContentType[contentType]!;
      }
      originalName = fromDisposition.name;
    } else if (extByContentType.containsKey(contentType)) {
      ext = extByContentType[contentType]!;
    }
    if (requiredExt != null) {
      ext = requiredExt;
      if (originalName != null) {
        originalName = p.setExtension(originalName, requiredExt);
      }
    }

    final destPath = destPathNoExt + ext;
    await File(stagingPath).rename(destPath);
    return DownloadedAsset(
      path: destPath,
      ext: ext,
      size: response.size,
      originalName: originalName,
    );
  }

  /// מתרגמת כשל רשת להודעה למשתמש. `TimeoutException` הוא המקרה השכיח
  /// ביותר, והטקסט הגולמי שלו ("Future not completed") אינו אומר דבר.
  static String describeError(Object error) => error is TimeoutException
      ? AppL10n.strings.pluginsDomain.networkTimedOut
      : '$error';

  String absolute(String url) =>
      (url.startsWith('http://') || url.startsWith('https://'))
          ? url
          : '$baseUrl$url';

  void dispose() => _client.close();

  static const Set<String> mediaExtensions = {
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.gif',
  };

  static const Map<String, String> extByContentType = {
    'image/png': '.png',
    'image/jpeg': '.jpg',
    'image/jpg': '.jpg',
    'image/webp': '.webp',
    'image/gif': '.gif',
    'image/svg+xml': '.svg',
  };

  /// מפרק כותרת `Content-Disposition` לשם קובץ וסיומת. תומך גם בצורת
  /// `filename*=UTF-8''` (שמות עבריים מגיעים כך) וגם ב-`filename="..."`.
  static ContentDispositionName? parseContentDisposition(String? header) {
    if (header == null || header.isEmpty) return null;

    final utf8Match = RegExp(
      r"filename\*=UTF-8''([^;]+)",
      caseSensitive: false,
    ).firstMatch(header);
    if (utf8Match != null) {
      try {
        final name = Uri.decodeComponent(utf8Match.group(1)!);
        return ContentDispositionName(name, p.extension(name));
      } catch (_) {
        // כתובת מקודדת פגומה — ננסה את הצורה הפשוטה למטה.
      }
    }

    final plainMatch = RegExp(
      r'filename="?([^";]+)"?',
      caseSensitive: false,
    ).firstMatch(header);
    if (plainMatch != null) {
      final name = plainMatch.group(1)!;
      return ContentDispositionName(name, p.extension(name));
    }
    return null;
  }

  static String _trimTrailingSlash(String url) =>
      url.endsWith('/') ? url.substring(0, url.length - 1) : url;
}

class ContentDispositionName {
  const ContentDispositionName(this.name, this.ext);
  final String name;
  final String ext;
}

class PluginStoreException implements Exception {
  const PluginStoreException(this.message);
  final String message;

  @override
  String toString() => message;
}

class _HttpStatusException extends PluginStoreException {
  const _HttpStatusException(super.message, this.status);
  final int status;
}

class PluginStoreShabbatException extends PluginStoreException {
  const PluginStoreShabbatException(super.message);
}
