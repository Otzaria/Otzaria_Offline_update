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

  Future<bool?> reads(String? launchPath) async =>
      (await bundledSemanticCatalog(
        launchPath,
        operatingSystem: 'linux',
      )).reads;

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
      expect(await reads(exe), isTrue);
    },
  );

  test(
    'a bundled catalogue tells whether Otzaria installs a keyed set',
    () async {
      await manifest({
        asset: [
          {'asset': asset},
        ],
      });
      Future<bool> keyed() async =>
          (await bundledSemanticCatalog(exe, operatingSystem: 'linux')).keyed;
      expect(await keyed(), isFalse);
      await File(
        p.join(root, asset),
      ).writeAsString(FixtureModel('a', '-keyed-').catalogJson());
      expect(await keyed(), isTrue);
      expect(await reads(exe), isTrue);
    },
  );

  test('a leftover catalogue after downgrade does not prove support', () async {
    await manifest({
      'assets/old.json': [
        {'asset': 'assets/old.json'},
      ],
    });
    expect(await reads(exe), isFalse);
  });

  test('missing or damaged bundle metadata is unproven', () async {
    expect(await reads(exe), isNull);
    await File(p.join(root, 'AssetManifest.bin')).writeAsBytes([255]);
    expect(await reads(exe), isNull);
    await manifest({
      asset: [
        {'asset': asset},
      ],
    });
    await File(p.join(root, asset)).writeAsString('{}');
    expect(await reads(exe), isNull);
    expect(await reads(null), isNull);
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
