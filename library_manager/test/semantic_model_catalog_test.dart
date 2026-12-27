import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:library_manager/src/services/semantic_model_catalog.dart';
import 'package:test/test.dart';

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
}
