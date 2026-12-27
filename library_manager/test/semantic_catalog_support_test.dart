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

  Future<bool?> keyed(String? launchPath) async =>
      switch (await bundledKeyedProfile(launchPath, operatingSystem: 'linux')) {
        null => null,
        (:final keyed) => keyed != null,
      };

  Future<void> manifest(Map<String, Object> assets) async {
    final encoded = const StandardMessageCodec().encodeMessage(assets)!;
    await File(p.join(root, 'AssetManifest.bin')).writeAsBytes(
      encoded.buffer.asUint8List(encoded.offsetInBytes, encoded.lengthInBytes),
    );
  }

  test(
    'a bundled catalogue tells whether Otzaria installs a keyed set',
    () async {
      await manifest({
        asset: [
          {'asset': asset},
        ],
      });
      expect(await keyed(exe), isFalse);
      await File(
        p.join(root, asset),
      ).writeAsString(FixtureModel('a', '-keyed-').catalogJson());
      expect(await keyed(exe), isTrue);
    },
  );

  test('a leftover catalogue after downgrade does not prove support', () async {
    await File(
      p.join(root, asset),
    ).writeAsString(FixtureModel('a', '-keyed-').catalogJson());
    await manifest({
      'assets/old.json': [
        {'asset': 'assets/old.json'},
      ],
    });
    expect(await keyed(exe), isFalse);
  });

  test('missing or damaged bundle metadata is unproven', () async {
    expect(await keyed(exe), isNull);
    await File(p.join(root, 'AssetManifest.bin')).writeAsBytes([255]);
    expect(await keyed(exe), isNull);
    await manifest({
      asset: [
        {'asset': asset},
      ],
    });
    await File(p.join(root, asset)).writeAsString('{}');
    expect(await keyed(exe), isNull);
    expect(await keyed(null), isNull);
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
