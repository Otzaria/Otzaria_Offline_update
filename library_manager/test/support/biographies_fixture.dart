import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

Uint8List biographyBundle(String tag, {String id = 'Q123'}) =>
    Uint8List.fromList(
      gzip.encode(
        utf8.encode(
          jsonEncode({
            'format': 'biographies-app',
            'version': 1,
            'release': tag,
            'eras': [
              {'key': 'acharonim', 'label': 'אחרונים'},
            ],
            'entries': [
              {'id': id, 'name': 'רבי פלוני', 'era': 'acharonim'},
            ],
          }),
        ),
      ),
    );

class BiographyMapFixture {
  const BiographyMapFixture({this.revision = 1, this.invalid = false});

  final int revision;
  final bool invalid;
  String get commit => revision.toRadixString(16).padLeft(40, '1');
  String get tree => revision.toRadixString(16).padLeft(40, '2');
  String get date => DateTime.utc(2026, 10, revision).toIso8601String();
  Uint8List get bytes => Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'version': invalid ? 2 : 1,
        'authors': {'רש״י': revision == 1 ? 'Q123' : 'Q234'},
        'displayDetails': {
          'רש״י': {'fullName': 'רבי שלמה יצחקי', 'sourceKey': 'רש״י'},
        },
      }),
    ),
  );
  String get blob => sha1.convert([
    ...utf8.encode('blob ${bytes.length}\u0000'),
    ...bytes,
  ]).toString();
  static const commitsPath = '/repos/Otzaria/otzaria-library/commits';
  String get treePath => '/repos/Otzaria/otzaria-library/git/trees/$tree';
  Uri get raw => Uri.parse(
    'https://raw.githubusercontent.com/Otzaria/otzaria-library/$commit/author_biographies.json',
  );

  Uint8List? response(Uri uri) {
    if (uri == raw) return bytes;
    Object payload;
    if (uri.host != 'api.github.com') return null;
    if (uri.path == commitsPath &&
        uri.queryParameters['sha'] == 'main' &&
        uri.queryParameters['path'] == 'author_biographies.json' &&
        uri.queryParameters['per_page'] == '2') {
      payload = [
        {
          'sha': commit,
          'commit': {
            'committer': {'date': date},
            'tree': {'sha': tree},
          },
        },
        if (revision > 1)
          {
            'commit': {
              'tree': {'sha': BiographyMapFixture(revision: revision - 1).tree},
            },
          },
      ];
    } else if (revision > 1 &&
        uri.path == BiographyMapFixture(revision: revision - 1).treePath) {
      return BiographyMapFixture(revision: revision - 1).response(uri);
    } else if (uri.path == treePath) {
      payload = {
        'tree': [
          {
            'path': 'author_biographies.json',
            'type': 'blob',
            'size': bytes.length,
            'sha': blob,
          },
        ],
      };
    } else {
      return null;
    }
    return Uint8List.fromList(utf8.encode(jsonEncode(payload)));
  }
}
