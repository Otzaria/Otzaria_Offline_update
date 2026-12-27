import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:library_manager/src/services/semantic_catalog_store.dart';
import 'package:library_manager/src/services/semantic_model_catalog.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

final _fixture = File(
  'test/fixtures/semantic_catalog_r2.json',
).readAsStringSync();

Map<String, dynamic> _json() => jsonDecode(_fixture) as Map<String, dynamic>;

Map<String, dynamic> _profile(Map<String, dynamic> json) =>
    (json['profiles'] as List).single as Map<String, dynamic>;

String _encode(Map<String, dynamic> json) => jsonEncode(json);

void main() {
  group('parse', () {
    test('a valid catalogue yields the recommended profile', () {
      final catalog = SemanticModelCatalog.parse(_fixture);
      expect(catalog.revision, 2);
      expect(catalog.recommended, 'daas-p256-e4l8-v2');
      final profile = catalog.preferred!;
      expect(profile.familyId, 'otzaria/Daas-P256-v1');
      expect(profile.folder, 'semantic-catalog-daas-p256-e4l8-v2');
      expect(profile.vectorReleasePrefix, 'vectors-daas-p256-windows-');
      expect(profile.files.map((f) => f.name), [
        'model.onnx',
        'tokenizer.json',
        'model.json',
        'LICENSE',
        'NOTICE.md',
      ]);
    });

    test('a catalogue recommending nothing has no preferred profile', () {
      final json = _json()..['recommended'] = null;
      expect(SemanticModelCatalog.parse(_encode(json)).preferred, isNull);
    });

    final corrupt = <String, String Function()>{
      'not json': () => '{',
      'too large': () => ' ' * 262145,
      'schema version': () => _encode(_json()..['schemaVersion'] = 2),
      'revision zero': () => _encode(_json()..['revision'] = 0),
      'unknown recommended': () => _encode(_json()..['recommended'] = 'nope'),
      'untrusted host': () {
        final json = _json();
        _profile(json)['baseUrl'] =
            'https://example.com/Otzaria/otzaria-semantic-search/releases/download/x';
        return _encode(json);
      },
      'latest tag': () {
        final json = _json();
        _profile(json)['baseUrl'] =
            'https://github.com/Otzaria/otzaria-semantic-search/releases/download/latest';
        return _encode(json);
      },
      'bad prefix': () {
        final json = _json();
        _profile(json)['vectorReleasePrefix'] = 'other-';
        return _encode(json);
      },
      'graph hash differs from the package checksum': () {
        final json = _json();
        (_profile(json)['graph'] as Map)['sha256'] = 'a' * 64;
        return _encode(json);
      },
      'graph size differs from the package checksum': () {
        final json = _json();
        (_profile(json)['graph'] as Map)['size'] = 1;
        return _encode(json);
      },
      'identity hash differs from its text': () {
        final json = _json();
        (_profile(json)['identity'] as Map)['sha256'] = 'b' * 64;
        return _encode(json);
      },
      'duplicate profile': () {
        final json = _json();
        (json['profiles'] as List).add(_profile(json));
        return _encode(json);
      },
    };
    for (final entry in corrupt.entries) {
      test('rejects: ${entry.key}', () {
        expect(
          () => SemanticModelCatalog.parse(entry.value()),
          throwsFormatException,
        );
      });
    }

    String at(String baseUrl) {
      final json = _json();
      _profile(json)['baseUrl'] = baseUrl;
      return _encode(json);
    }

    test('accepts a model in the current and in the archived repository', () {
      for (final repository in [
        'SeforimSemanticSearch',
        'otzaria-semantic-search',
      ]) {
        final url =
            'https://github.com/Otzaria/$repository/releases/download/model-x';
        expect(SemanticModelCatalog.parse(at(url)).preferred!.baseUrl, url);
      }
    });

    const releases = 'Otzaria/SeforimSemanticSearch/releases/download';
    for (final url in [
      'http://github.com/$releases/x',
      'https://github.com:444/$releases/x',
      'https://user@github.com/$releases/x',
      'https://github.com.example.com/$releases/x',
      'https://www.github.com/$releases/x',
      'https://github.com/$releases/x?a=1',
      'https://github.com/$releases/x#a',
      'https://github.com/$releases/x/',
      'https://github.com/$releases/latest',
      'https://github.com/$releases',
      'https://github.com/$releases/..',
      'https://github.com/Otzaria/SeforimSemanticSearch/releases/latest/x',
      'https://github.com/Otzaria/SeforimSemanticSearch2/releases/download/x',
      'https://github.com/Otzaria/seforimsemanticsearch/releases/download/x',
      'https://github.com/Otzaria/SeforimSearchEngine/releases/download/x',
      'https://github.com/0tzaria/SeforimSemanticSearch/releases/download/x',
      'https://github.com/SeforimSemanticSearch/Otzaria/releases/download/x',
      'https://github.com/Otzaria%2FSeforimSemanticSearch/a/releases/download/x',
    ]) {
      test('rejects a model at $url', () {
        expect(
          () => SemanticModelCatalog.parse(at(url)),
          throwsFormatException,
        );
      });
    }

    Map<String, dynamic> withIdentity(
      void Function(Map<String, dynamic>) edit,
    ) {
      final json = _json();
      final profile = _profile(json);
      final decoded =
          jsonDecode(profile['identityJson'] as String) as Map<String, dynamic>;
      edit(decoded);
      final raw = jsonEncode(decoded);
      profile['identityJson'] = raw;
      (profile['identity'] as Map)
        ..['size'] = utf8.encode(raw).length
        ..['sha256'] = sha256.convert(utf8.encode(raw)).toString();
      return json;
    }

    test('parity: the real catalogue parses as Otzaria reads it', () {
      final catalog = SemanticModelCatalog.parse(_fixture);
      expect(catalog.rawJson, _fixture);
      expect(catalog.replaceLegacySelection, isTrue);
      expect(catalog.profiles.keys, ['daas-p256-e4l8-v2']);
      final profile = catalog.preferred!;
      expect(profile.embeddingDim, 256);
      expect(profile.chunkingIdentity, 5649720201833056504);
      expect(profile.identityJson, contains('"query_packages"'));
      expect(profile.notice?.name, 'NOTICE.md');
    });

    test('replaceLegacySelection is a bool or absent', () {
      final json = _json();
      for (final good in [true, false, null]) {
        json['replaceLegacySelection'] = good;
        expect(
          SemanticModelCatalog.parse(_encode(json)).replaceLegacySelection,
          good == true,
        );
      }
      for (final bad in ['true', 1, 0, [], {}]) {
        json['replaceLegacySelection'] = bad;
        expect(
          () => SemanticModelCatalog.parse(_encode(json)),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });

    for (final entry in <String, void Function(Map<String, dynamic>)>{
      'a package that is not an object': (m) =>
          (m['query_packages'] as List).add('int8'),
      'a package without a checksum': (m) =>
          (m['query_packages'] as List).add({'quantization': 'fp16'}),
      'a package without a quantization': (m) =>
          (m['query_packages'] as List).add({'checksum': 'c' * 64}),
      'a package with a numeric checksum': (m) => (m['query_packages'] as List)
          .add({'checksum': 1, 'quantization': 'fp16'}),
    }.entries) {
      test('rejects ${entry.key} in query_packages', () {
        expect(
          () => SemanticModelCatalog.parse(_encode(withIdentity(entry.value))),
          throwsFormatException,
        );
      });
    }

    test('the first int8 package is the one that counts', () {
      final extra = {'checksum': 'd' * 64, 'quantization': 'int8'};
      expect(
        SemanticModelCatalog.parse(
          _encode(
            withIdentity((m) => (m['query_packages'] as List).add(extra)),
          ),
        ).preferred,
        isNotNull,
        reason: 'a later int8 package does not override the first',
      );
      expect(
        () => SemanticModelCatalog.parse(
          _encode(
            withIdentity((m) => (m['query_packages'] as List).insert(0, extra)),
          ),
        ),
        throwsFormatException,
        reason: 'an earlier int8 package is the one checked',
      );
    });

    for (final name in [
      'NOTICE.',
      'nul',
      'NUL.txt',
      'Com1',
      'lpt9.md',
      'CON',
      'aux.',
    ]) {
      test('rejects the file name "$name"', () {
        final json = _json();
        (_profile(json)['notice'] as Map)['name'] = name;
        expect(
          () => SemanticModelCatalog.parse(_encode(json)),
          throwsFormatException,
        );
      });
    }

    test('accepts names that only resemble a device', () {
      final json = _json();
      (_profile(json)['notice'] as Map)['name'] = 'console.md';
      expect(SemanticModelCatalog.parse(_encode(json)).preferred, isNotNull);
    });

    for (final name in ['MODEL.JSON', 'TOKENIZER.JSON', 'MODEL.ONNX']) {
      test('rejects the case-insensitive file collision "$name"', () {
        final json = _json();
        (_profile(json)['notice'] as Map)['name'] = name;
        expect(
          () => SemanticModelCatalog.parse(_encode(json)),
          throwsFormatException,
        );
      });
    }

    test('rejects a bundled model family', () {
      final json = _json();
      final profile = _profile(json);
      final identity = (profile['identityJson'] as String).replaceFirst(
        'otzaria/Daas-P256-v1',
        'otzaria/Meivin-Embed-QA491-native256',
      );
      profile['identityJson'] = identity;
      expect(
        () => SemanticModelCatalog.parse(_encode(json)),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('new model family'),
          ),
        ),
      );
    });
  });

  group('store', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('catalog_store'));
    tearDown(() => dir.deleteSync(recursive: true));

    SemanticCatalogStore store(String Function() body, {int status = 200}) =>
        SemanticCatalogStore(
          dir.path,
          client: MockClient(
            (_) async => http.Response.bytes(utf8.encode(body()), status),
          ),
        );

    String newer() => _encode(_json()..['revision'] = 3);

    test('an empty drive takes the first valid catalogue', () async {
      final result = await store(() => _fixture).refresh();
      expect(result, SemanticCatalogRefresh.updated);
      expect(store(() => '').load()!.revision, 2);
    });

    test('the same revision changes nothing', () async {
      await store(() => _fixture).refresh();
      expect(
        await store(() => _fixture).refresh(),
        SemanticCatalogRefresh.unchanged,
      );
    });

    test('the same revision ignores JSON object key order', () async {
      await store(() => _fixture).refresh();
      final reversed = Map<String, dynamic>.fromEntries(
        _json().entries.toList().reversed,
      );
      expect(
        await store(() => _encode(reversed)).refresh(),
        SemanticCatalogRefresh.unchanged,
      );
    });

    test('a higher revision cannot change an existing profile ID', () async {
      await store(() => fixtureModel.catalogJson()).refresh();
      final changed = FixtureModel('b').profile()..['id'] = fixtureModel.id;
      final raw = jsonEncode({
        'schemaVersion': 1,
        'revision': 2,
        'recommended': fixtureModel.id,
        'profiles': [changed],
      });
      expect(await store(() => raw).refresh(), SemanticCatalogRefresh.invalid);
      expect(store(() => '').load()!.revision, 1);
    });

    for (final reuseFamily in [false, true]) {
      test(
        'removed profiles cannot ${reuseFamily ? 'reuse a family' : 'change their ID descriptor'}',
        () async {
          await store(() => fixtureModel.catalogJson()).refresh();
          await store(
            () => jsonEncode({
              'schemaVersion': 1,
              'revision': 2,
              'recommended': null,
              'profiles': [],
            }),
          ).refresh();
          final changed = reuseFamily
              ? (fixtureModel.profile()..['id'] = 'new-id')
              : (FixtureModel('b').profile()..['id'] = fixtureModel.id);
          final raw = jsonEncode({
            'schemaVersion': 1,
            'revision': 3,
            'recommended': changed['id'],
            'profiles': [changed],
          });
          expect(
            await store(() => raw).refresh(),
            SemanticCatalogRefresh.invalid,
          );
          expect(store(() => '').load()!.revision, 2);
        },
      );
    }

    test(
      'commit rechecks a candidate against a newer stored revision',
      () async {
        final candidate = (await store(() => _fixture).fetch()).candidate!;
        await store(newer).refresh();
        await expectLater(
          store(() => '').commit(candidate),
          throwsFormatException,
        );
        expect(store(() => '').load()!.revision, 3);
      },
    );

    test('history cannot grow beyond the app cache limit', () async {
      for (var i = 0; i < 64; i++) {
        expect(
          await store(
            () => FixtureModel('v$i').catalogJson(revision: i + 1),
          ).refresh(),
          SemanticCatalogRefresh.updated,
        );
      }
      expect(
        await store(
          () => FixtureModel('v64').catalogJson(revision: 65),
        ).refresh(),
        SemanticCatalogRefresh.invalid,
      );
      expect(store(() => '').load()!.revision, 64);
    });

    test(
      'cache uses the app schema and preserves its migration revision',
      () async {
        await store(() => _fixture).refresh();
        final file = File(p.join(dir.path, SemanticCatalogStore.fileName));
        final json = jsonDecode(file.readAsStringSync()) as Map;
        expect(json['catalogue'], _fixture);
        expect(json['history'], hasLength(1));
        expect(json['migrationRevision'], 0);
        json['migrationRevision'] = 2;
        file.writeAsStringSync(jsonEncode(json));
        await store(newer).refresh();
        expect(
          (jsonDecode(file.readAsStringSync()) as Map)['migrationRevision'],
          2,
        );
      },
    );

    const movedUrl =
        'https://github.com/Otzaria/SeforimSemanticSearch/releases/download/model-daas-p256-e4l8-v2';

    test('a model whose address alone moved replaces the stored one', () async {
      await store(() => _fixture).refresh();
      final json = _json()..['revision'] = 3;
      _profile(json)['baseUrl'] = movedUrl;
      expect(
        await store(() => _encode(json)).refresh(),
        SemanticCatalogRefresh.updated,
      );
      final stored = store(() => '');
      expect(stored.load()!.preferred!.baseUrl, movedUrl);
      expect(stored.modelFolders, hasLength(1));

      // Back to the archived address, as a machine with an older app may be.
      expect(
        await store(() => _encode(_json()..['revision'] = 4)).refresh(),
        SemanticCatalogRefresh.updated,
      );
    });

    test('the vectors prefix may move too, the revision must rise', () async {
      await store(() => _fixture).refresh();
      final json = _json();
      _profile(json)
        ..['baseUrl'] = movedUrl
        ..['vectorReleasePrefix'] = 'vectors-daas-p256-other-';
      expect(
        await store(() => _encode(json)).refresh(),
        SemanticCatalogRefresh.invalid,
      );
      expect(
        await store(() => _encode(json..['revision'] = 3)).refresh(),
        SemanticCatalogRefresh.updated,
      );
    });

    for (final entry in <String, void Function(Map<String, dynamic>)>{
      'a hash': (profile) => (profile['license'] as Map)['sha256'] = 'a' * 64,
      'a size': (profile) => (profile['license'] as Map)['size'] = 1,
      'a file name': (profile) =>
          (profile['notice'] as Map)['name'] = 'NOTICE.txt',
      'a dropped file': (profile) => profile.remove('notice'),
      'the identity': (profile) {
        final raw = (profile['identityJson'] as String).replaceFirst(
          '"quantization": "fp32"',
          '"quantization": "fp16"',
        );
        profile['identityJson'] = raw;
        (profile['identity'] as Map)['sha256'] = sha256
            .convert(utf8.encode(raw))
            .toString();
      },
    }.entries) {
      test('a moved address does not let ${entry.key} change', () async {
        await store(() => _fixture).refresh();
        final json = _json()..['revision'] = 3;
        final profile = _profile(json)..['baseUrl'] = movedUrl;
        entry.value(profile);
        expect(SemanticModelCatalog.parse(_encode(json)).revision, 3);
        expect(
          await store(() => _encode(json)).refresh(),
          SemanticCatalogRefresh.invalid,
        );
        expect(store(() => '').load()!.revision, 2);
      });
    }

    test('a higher revision replaces the stored one', () async {
      await store(() => _fixture).refresh();
      expect(await store(newer).refresh(), SemanticCatalogRefresh.updated);
      expect(store(() => '').load()!.revision, 3);
    });

    test('a lower revision keeps the stored catalogue', () async {
      await store(newer).refresh();
      final before = File(
        p.join(dir.path, SemanticCatalogStore.fileName),
      ).readAsStringSync();
      expect(
        await store(() => _fixture).refresh(),
        SemanticCatalogRefresh.older,
      );
      expect(
        File(
          p.join(dir.path, SemanticCatalogStore.fileName),
        ).readAsStringSync(),
        before,
      );
    });

    test('the same revision with other content is refused', () async {
      await store(() => _fixture).refresh();
      final changed = _encode(_json()..['recommended'] = null);
      expect(
        await store(() => changed).refresh(),
        SemanticCatalogRefresh.invalid,
      );
      expect(store(() => '').load()!.recommended, 'daas-p256-e4l8-v2');
    });

    test('a corrupt answer keeps the stored catalogue', () async {
      await store(() => _fixture).refresh();
      expect(await store(() => '{').refresh(), SemanticCatalogRefresh.invalid);
      expect(store(() => '').load()!.revision, 2);
    });

    test('a server error keeps the stored catalogue', () async {
      await store(() => _fixture).refresh();
      expect(
        await store(() => 'x', status: 500).refresh(),
        SemanticCatalogRefresh.unreachable,
      );
      expect(store(() => '').load()!.revision, 2);
    });

    test('no network keeps the stored catalogue and writes nothing', () async {
      final offline = SemanticCatalogStore(
        dir.path,
        client: MockClient((_) async => throw const SocketException('down')),
      );
      expect(await offline.refresh(), SemanticCatalogRefresh.unreachable);
      expect(File(offline.path).existsSync(), isFalse);
      expect(dir.listSync(), isEmpty);
    });

    test('an oversized answer is not stored', () async {
      expect(
        await store(() => 'x' * 262145).refresh(),
        SemanticCatalogRefresh.unreachable,
      );
      expect(dir.listSync(), isEmpty);
    });

    SemanticCatalogStore streaming(
      Stream<List<int>> Function() body, {
      int? contentLength,
      Map<String, String> headers = const {},
    }) => SemanticCatalogStore(
      dir.path,
      client: MockClient.streaming(
        (request, _) async => http.StreamedResponse(
          body(),
          200,
          contentLength: contentLength,
          headers: headers,
        ),
      ),
    );

    test('the body is decoded as UTF-8 whatever the header says', () async {
      final store = streaming(
        () => Stream.value(utf8.encode(_fixture)),
        headers: {'content-type': 'text/plain; charset=iso-8859-1'},
      );
      expect(await store.refresh(), SemanticCatalogRefresh.updated);
      expect(store.load()!.preferred!.label, 'דעת');
    });

    test('a leading byte order mark is dropped', () async {
      final store = streaming(
        () => Stream.value([0xEF, 0xBB, 0xBF, ...utf8.encode(_fixture)]),
      );
      expect(await store.refresh(), SemanticCatalogRefresh.updated);
      expect(store.load()!.rawJson, _fixture);
    });

    test('bytes that are not UTF-8 make an invalid answer', () async {
      final store = streaming(
        () => Stream.value([...utf8.encode('{"a":"'), 0xFF, 0xFE, 0x22, 0x7D]),
      );
      expect(await store.refresh(), SemanticCatalogRefresh.invalid);
      expect(dir.listSync(), isEmpty);
    });

    test('a declared oversize is refused without reading the body', () async {
      var read = false;
      final store = streaming(() async* {
        read = true;
        yield [1];
      }, contentLength: kSemanticCatalogMaxBytes + 1);
      expect(await store.refresh(), SemanticCatalogRefresh.unreachable);
      expect(read, isFalse);
    });

    test('an undeclared oversize stops being read early', () async {
      var chunks = 0;
      final store = streaming(() async* {
        for (var i = 0; i < 100; i++) {
          chunks++;
          yield List.filled(100000, 0x20);
        }
      });
      expect(await store.refresh(), SemanticCatalogRefresh.unreachable);
      expect(chunks, lessThan(10));
    });

    test('fetch writes nothing until the candidate is committed', () async {
      final fetch = await store(() => _fixture).fetch();
      expect(fetch.outcome, SemanticCatalogRefresh.updated);
      expect(dir.listSync(), isEmpty);
      await store(() => '').commit(fetch.candidate!);
      expect(store(() => '').load()!.revision, 2);
    });
  });
}
