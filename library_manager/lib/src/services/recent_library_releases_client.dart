import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:seforim_library_updater/seforim_library_updater.dart';

/// מסנן רשת שענה 200 עם עמוד HTML במקום JSON. תת-מחלקה, כי המנוע מעביר
/// הלאה כמות שהיא רק חסימה מסוג [LibraryHttpException].
class LibraryHtmlBlockException extends LibraryHttpException {
  LibraryHtmlBlockException({required super.uri, required List<int> body})
    : super.fromResponse(
        http.Response.bytes(body, 200),
        message: AppL10n.strings.appDomain.networkBlockedByFilter(
          200,
          uri.host,
        ),
      );

  @override
  bool get isBlockedByFilter => true;
}

class RecentLibraryReleasesClient extends GithubLibraryReleaseClient {
  RecentLibraryReleasesClient({
    super.httpClient,
    this.reuseWindow = const Duration(minutes: 10),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration reuseWindow;
  final DateTime Function() _clock;
  ({DateTime at, List<LibraryRelease> releases})? _recent;

  Future<List<LibraryRelease>> fetchFreshReleases() async {
    final releases = List<LibraryRelease>.unmodifiable(
      await _detectHtml(
        Uri.https('api.github.com', '/repos/$owner/$repository/releases'),
        super.fetchReleases,
      ),
    );
    _recent = (at: _clock(), releases: releases);
    return releases;
  }

  @override
  Future<List<LibraryRelease>> fetchReleases() async {
    final recent = _recent;
    if (recent != null) {
      final age = _clock().difference(recent.at);
      if (!age.isNegative && age < reuseWindow) return recent.releases;
    }
    return fetchFreshReleases();
  }

  @override
  Future<DeltaManifest> fetchManifest(String url) =>
      _detectHtml(Uri.parse(url), () => super.fetchManifest(url));

  @override
  Future<ReleaseAsset> resolveSplitAsset(
    LibraryRelease release,
    ReleaseAsset manifestAsset,
  ) => _detectHtml(
    Uri.parse(manifestAsset.downloadUrl),
    () => super.resolveSplitAsset(release, manifestAsset),
  );

  static Future<T> _detectHtml<T>(Uri uri, Future<T> Function() fetch) async {
    try {
      return await fetch();
    } on FormatException catch (error, stack) {
      // בכשל jsonDecode ה-source הוא טקסט, ובכשל utf8.decode הוא בתים.
      final body = switch (error.source) {
        final String text => utf8.encode(text),
        final List<int> bytes => bytes,
        _ => null,
      };
      if (body == null || !_looksLikeHtml(body)) rethrow;
      Error.throwWithStackTrace(
        LibraryHtmlBlockException(uri: uri, body: body),
        stack,
      );
    }
  }

  static bool _looksLikeHtml(List<int> body) =>
      utf8.decode(body, allowMalformed: true).trimLeft().startsWith('<');

  void forgetReleases() => _recent = null;

  /// הרשימה האחרונה שנשלפה, בלי קשר לגילה — מה שההורדה הנוכחית ראתה.
  List<LibraryRelease>? get lastFetchedReleases => _recent?.releases;
}
