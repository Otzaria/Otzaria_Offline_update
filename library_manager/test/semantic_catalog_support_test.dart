import 'dart:io';

import 'package:flutter/services.dart';
import 'package:library_manager/src/services/semantic_catalog_support.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/semantic_fixtures.dart';

void main() {
  const asset = 'assets/semantic/catalog.json';
  late Directory temp;
  late String exe;
  late String root;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('catalog-support-');
    exe = p.posix.join(temp.path.replaceAll(r'\', '/'), 'bundle', 'otzaria');
    root = semanticCatalogAssetsRoot(exe, operatingSystem: 'linux')!;
    await Directory(p.join(root, 'assets', 'semantic')).create(recursive: true);
    await File(p.join(root, asset)).writeAsString(fixtureModel.catalogJson());
  });
  tearDown(() async => temp.delete(recursive: true));

  Future<void> manifest(Map<String, Object> assets) async {
    final encoded = const StandardMessageCodec().encodeMessage(assets)!;
    await File(p.join(root, 'AssetManifest.bin')).writeAsBytes(
      encoded.buffer.asUint8List(encoded.offsetInBytes, encoded.lengthInBytes),
    );
  }

  test(
    'the current bundle manifest proves catalogue support offline',
    () async {
      await manifest({
        asset: [
          {'asset': asset},
        ],
      });
      expect(await readsSemanticCatalog(exe, operatingSystem: 'linux'), isTrue);
    },
  );

  test('a leftover catalogue after downgrade does not prove support', () async {
    await manifest({
      'assets/old.json': [
        {'asset': 'assets/old.json'},
      ],
    });
    expect(await readsSemanticCatalog(exe, operatingSystem: 'linux'), isFalse);
  });

  test('missing or damaged bundle metadata is unproven', () async {
    expect(await readsSemanticCatalog(exe, operatingSystem: 'linux'), isNull);
    await File(p.join(root, 'AssetManifest.bin')).writeAsBytes([255]);
    expect(await readsSemanticCatalog(exe, operatingSystem: 'linux'), isNull);
    await manifest({
      asset: [
        {'asset': asset},
      ],
    });
    await File(p.join(root, asset)).writeAsString('{}');
    expect(await readsSemanticCatalog(exe, operatingSystem: 'linux'), isNull);
    expect(await readsSemanticCatalog(null), isNull);
  });

  test('bundle paths follow the target platform', () {
    expect(
      semanticCatalogAssetsRoot(
        r'C:\Otzaria\otzaria.exe',
        operatingSystem: 'windows',
      ),
      r'C:\Otzaria\data\flutter_assets',
    );
    expect(
      semanticCatalogAssetsRoot(
        '/Applications/Otzaria.app',
        operatingSystem: 'macos',
      ),
      '/Applications/Otzaria.app/Contents/Frameworks/App.framework/Resources/flutter_assets',
    );
  });
}
