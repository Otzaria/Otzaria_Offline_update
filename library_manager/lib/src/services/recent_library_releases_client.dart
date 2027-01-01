import 'package:http/http.dart' as http;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:seforim_library_updater/seforim_library_updater.dart';

class _LibraryHtmlBlockException extends LibraryHttpException {
  _LibraryHtmlBlockException(http.Response response, Uri uri)
    : super.fromResponse(
        response,
        uri: uri,
        message: AppL10n.strings.appDomain.networkBlockedByFilter(
          response.statusCode,
          uri.host,
        ),
      );

  @override
  bool get isBlockedByFilter => true;
}

class _LibraryJsonClient extends http.BaseClient {
  _LibraryJsonClient(http.Client? client)
    : _transport = client ?? http.Client(),
      _ownsTransport = client == null;

  final http.Client _transport;
  final bool _ownsTransport;

  @override
  Future<http.Response> get(Uri url, {Map<String, String>? headers}) async {
    final response = await _transport.get(url, headers: headers);
    if (response.statusCode == 200 && _startsWithMarkup(response.bodyBytes)) {
      throw _LibraryHtmlBlockException(response, url);
    }
    return response;
  }

  // Check the prefix without decoding the catalog before the updater reads it.
  static bool _startsWithMarkup(List<int> bytes) {
    var i =
        bytes.length >= 3 &&
            bytes[0] == 0xef &&
            bytes[1] == 0xbb &&
            bytes[2] == 0xbf
        ? 3
        : 0;
    for (; i < bytes.length; i++) {
      final byte = bytes[i];
      if (byte == 0x20 || (byte >= 0x09 && byte <= 0x0d)) continue;
      return byte == 0x3c;
    }
    return false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _transport.send(request);

  @override
  void close() {
    if (_ownsTransport) _transport.close();
  }
}

class RecentLibraryReleasesClient extends GithubLibraryReleaseClient {
  RecentLibraryReleasesClient({
    http.Client? httpClient,
    Duration reuseWindow = const Duration(minutes: 10),
    DateTime Function()? clock,
  }) : this._(_LibraryJsonClient(httpClient), reuseWindow, clock);

  RecentLibraryReleasesClient._(
    this._jsonClient,
    this.reuseWindow,
    DateTime Function()? clock,
  ) : _clock = clock ?? DateTime.now,
      super(httpClient: _jsonClient);

  final _LibraryJsonClient _jsonClient;

  @override
  void dispose() {
    _jsonClient.close();
    super.dispose();
  }

  final Duration reuseWindow;
  final DateTime Function() _clock;
  ({DateTime at, List<LibraryRelease> releases})? _recent;

  Future<List<LibraryRelease>> fetchFreshReleases() async {
    final releases = List<LibraryRelease>.unmodifiable(
      await super.fetchReleases(),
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

  void forgetReleases() => _recent = null;

  /// הרשימה האחרונה שנשלפה, בלי קשר לגילה — מה שההורדה הנוכחית ראתה.
  List<LibraryRelease>? get lastFetchedReleases => _recent?.releases;
}
