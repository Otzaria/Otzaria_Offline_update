import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';

import 'defender_models.dart';

/// החבילה המלאה העדכנית ביותר שמיקרוסופט מפרסמת לארכיטקטורה אחת.
class DefenderLatest {
  const DefenderLatest({
    required this.arch,
    required this.url,
    required this.version,
    this.engineVersion,
  });

  final DefenderArch arch;

  /// כתובת מגורסאת — אותה כתובת תמיד מחזירה אותו קובץ.
  final Uri url;
  final String version;
  final String? engineVersion;
}

/// העדכון היומי (`mpam-d.exe`) שמתאים לחבילה מלאה מסוימת.
class DefenderDeltaLatest {
  const DefenderDeltaLatest({
    required this.arch,
    required this.url,
    required this.version,
  });

  final DefenderArch arch;
  final Uri url;
  final String version;
}

/// מגלה את הגרסה העדכנית. הקישור הרשמי מפנה פעמיים; עוצרים בכתובת
/// השנייה ולא מבקשים אותה, כדי לא להתחיל הורדה של 200 מגה.
class DefenderOnlineClient {
  DefenderOnlineClient({
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 45),
    this.retryDelay = const Duration(seconds: 1),
  }) : _httpClient = httpClient ?? http.Client();

  /// לכל בקשה; קווים איטיים מאוד שכיחים אצל המשתמשים.
  Duration timeout;

  /// ההמתנה לפני ניסיון חוזר, וכפולה שלה לפני השלישי.
  Duration retryDelay;

  final http.Client _httpClient;

  static const int maxRedirects = 5;
  static const int maxAttempts = 3;
  static const Duration maxRetryAfter = Duration(seconds: 30);

  static bool isMicrosoftHost(Uri url) {
    final host = url.host.toLowerCase();
    return host == 'microsoft.com' || host.endsWith('.microsoft.com');
  }

  static Uri fwlink(DefenderArch arch) => Uri.https(
        'go.microsoft.com',
        '/fwlink/',
        {'LinkID': '121721', 'arch': arch.fwlinkArch},
      );

  /// הקישור שמבקש עדכון יומי לבסיס ולמנוע של החבילה המלאה שבכונן.
  static Uri deltaFwlink(
    DefenderArch arch, {
    required String baseVersion,
    String? engineVersion,
  }) =>
      Uri.https(
        'go.microsoft.com',
        '/fwlink/',
        {
          'LinkID': '121721',
          'arch': arch.fwlinkArch,
          if (engineVersion != null) 'eng': engineVersion,
          'avdelta': baseVersion,
          'asdelta': baseVersion,
        },
      );

  Future<DefenderLatest> resolveLatest(
    DefenderArch arch, {
    bool Function()? isCancelled,
  }) async {
    final end = await _follow(
      fwlink(arch),
      (url) => parseVersionedUrl(arch, url) != null,
      isCancelled,
    );
    final latest = parseVersionedUrl(arch, end);
    if (latest == null) throw DefenderException(_t.latestNotFound);
    return latest;
  }

  /// `null` כשמיקרוסופט עונה בחבילה אחרת (בסיס או מנוע שונים מאלה של
  /// [baseVersion]/[engineVersion]) — כלומר אין עדכון יומי לחבילה שבכונן.
  Future<DefenderDeltaLatest?> resolveDelta(
    DefenderArch arch, {
    required String baseVersion,
    String? engineVersion,
    bool Function()? isCancelled,
  }) async {
    final end = await _follow(
      deltaFwlink(
        arch,
        baseVersion: baseVersion,
        engineVersion: engineVersion,
      ),
      (url) => url.path.toLowerCase().endsWith('.exe'),
      isCancelled,
    );
    final version = end.queryParameters['packageVersion'];
    if (!end.path.toLowerCase().endsWith('/mpam-d.exe') ||
        !isDefenderVersion(version)) {
      return null;
    }
    return DefenderDeltaLatest(arch: arch, url: end, version: version!);
  }

  DefenderStrings get _t => AppL10n.strings.defender;

  Future<Uri> _follow(
    Uri start,
    bool Function(Uri url) isFinal,
    bool Function()? isCancelled,
  ) async {
    final t = _t;
    var current = start;
    for (var hop = 0; hop <= maxRedirects; hop++) {
      if (current.scheme != 'https') {
        throw DefenderException(t.unsafeRedirect);
      }
      if (!isMicrosoftHost(current)) {
        throw DefenderException(t.untrustedHost(current.host));
      }
      if (isFinal(current)) return current;
      if (hop == maxRedirects) break;

      final (:status, :location) = await _getWithRetry(current, isCancelled);
      if (status < 300 || status >= 400 || location == null) {
        if (status == 418) {
          throw NetworkBlockedException(uri: current, statusCode: status);
        }
        if (status >= 400) {
          throw DefenderException(t.downloadStatus(status));
        }
        throw DefenderException(t.latestNotFound);
      }
      final Uri next;
      try {
        next = current.resolve(location);
      } on FormatException {
        throw DefenderException(t.latestNotFound);
      }
      current = next;
    }
    throw DefenderException(t.latestNotFound);
  }

  /// `null` כשהכתובת אינה כתובת חבילה מגורסאת.
  static DefenderLatest? parseVersionedUrl(DefenderArch arch, Uri url) {
    if (!url.path.toLowerCase().endsWith('/mpam-fe.exe')) return null;
    final version = url.queryParameters['packageVersion'];
    if (!isDefenderVersion(version)) return null;
    final engine = url.queryParameters['engineVersion'];
    return DefenderLatest(
      arch: arch,
      url: url,
      version: version!,
      engineVersion: isDefenderVersion(engine) ? engine : null,
    );
  }

  static bool _temporaryStatus(int status) =>
      status == 408 || status == 429 || (status >= 500 && status <= 504);

  /// ניסיון חוזר על ניתוק, פסק זמן ו-5xx/429, עם `Retry-After` כשיש.
  Future<({int status, String? location})> _getWithRetry(
    Uri url,
    bool Function()? isCancelled,
  ) async {
    for (var attempt = 1;; attempt++) {
      _checkCancelled(isCancelled);
      final last = attempt >= maxAttempts;
      Duration? retryAfter;
      try {
        final response = await _cancellable(_get(url), isCancelled);
        if (last || !_temporaryStatus(response.status)) {
          return (status: response.status, location: response.location);
        }
        retryAfter = response.retryAfter;
      } on TimeoutException {
        if (last) rethrow;
      } on SocketException {
        if (last) rethrow;
      } on http.ClientException {
        if (last) rethrow;
      }
      await _pause(retryAfter ?? retryDelay * attempt, isCancelled);
    }
  }

  /// בקשה תקועה לא מחכה לפסק הזמן כשהמשתמש ביטל.
  static Future<T> _cancellable<T>(
    Future<T> request,
    bool Function()? isCancelled,
  ) {
    if (isCancelled == null) return request;
    final done = Completer<T>();
    final timer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (isCancelled() && !done.isCompleted) {
        done.completeError(const DefenderCancelled());
      }
    });
    request.then(
      (value) {
        if (!done.isCompleted) done.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        if (!done.isCompleted) done.completeError(error, stack);
      },
    );
    return done.future.whenComplete(timer.cancel);
  }

  static void _checkCancelled(bool Function()? isCancelled) {
    if (isCancelled?.call() ?? false) throw const DefenderCancelled();
  }

  /// ממתין בפרוסות קצרות, כדי שביטול לא יחכה לסוף ההמתנה.
  static Future<void> _pause(
    Duration total,
    bool Function()? isCancelled,
  ) async {
    const slice = Duration(milliseconds: 250);
    var left = total > maxRetryAfter ? maxRetryAfter : total;
    while (left > Duration.zero) {
      _checkCancelled(isCancelled);
      final step = left < slice ? left : slice;
      await Future<void>.delayed(step);
      left -= step;
    }
    _checkCancelled(isCancelled);
  }

  Future<({int status, String? location, Duration? retryAfter})> _get(
    Uri url,
  ) async {
    final request = http.Request('GET', url)
      ..followRedirects = false
      ..headers['Accept-Encoding'] = 'identity';
    try {
      final response = await _httpClient.send(request).timeout(timeout);
      await response.stream.listen((_) {}).cancel();
      final seconds = int.tryParse(response.headers['retry-after'] ?? '');
      return (
        status: response.statusCode,
        location: response.headers['location'],
        retryAfter:
            seconds == null || seconds < 0 ? null : Duration(seconds: seconds),
      );
    } on TlsException catch (e) {
      throw NetworkCertificateException(uri: url, cause: e);
    }
  }

  void dispose() => _httpClient.close();
}
