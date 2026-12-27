import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:otzaria_manager/otzaria_manager.dart' show OtzariaDataRoot;
import 'package:path/path.dart' as p;

import 'semantic_model_catalog.dart';

const _catalogAsset = 'assets/semantic/catalog.json';

String? semanticCatalogAssetsRoot(
  String? launchPath, {
  String? operatingSystem,
}) {
  final system = operatingSystem ?? Platform.operatingSystem;
  final exeDir = OtzariaDataRoot.exeDirOf(launchPath, operatingSystem: system);
  if (exeDir == null) return null;
  final path = system == 'windows' ? p.windows : p.posix;
  return switch (system) {
    'windows' || 'linux' => path.join(exeDir, 'data', 'flutter_assets'),
    'macos' => path.normalize(
      path.join(
        exeDir,
        '..',
        'Frameworks',
        'App.framework',
        'Resources',
        'flutter_assets',
      ),
    ),
    _ => null,
  };
}

/// The keyed set that the installed Otzaria's own catalogue names, if any; `null`
/// when that is not known. A leftover catalogue after a downgrade proves nothing.
Future<({SemanticCatalogProfile? keyed})?> bundledKeyedProfile(
  String? launchPath, {
  String? operatingSystem,
}) async {
  final root = semanticCatalogAssetsRoot(
    launchPath,
    operatingSystem: operatingSystem,
  );
  if (root == null) return null;
  try {
    final manifest = File(p.join(root, 'AssetManifest.bin'));
    if (await manifest.length() > 4 * 1024 * 1024) return null;
    final bytes = await manifest.readAsBytes();
    if (bytes.length > 4 * 1024 * 1024) return null;
    final assets = const StandardMessageCodec().decodeMessage(
      ByteData.sublistView(bytes),
    );
    if (assets is! Map) return null;
    final entries = assets[_catalogAsset];
    if (entries is! List ||
        !entries.any(
          (entry) => entry is Map && entry['asset'] == _catalogAsset,
        )) {
      return (keyed: null);
    }
    final catalog = File(p.joinAll([root, ..._catalogAsset.split('/')]));
    if (await catalog.length() > kSemanticCatalogMaxBytes) return null;
    final preferred = SemanticModelCatalog.parse(
      utf8.decode(await catalog.readAsBytes()),
    ).preferred;
    return (keyed: preferred?.isKeyed ?? false ? preferred : null);
  } on Object {
    return null;
  }
}
