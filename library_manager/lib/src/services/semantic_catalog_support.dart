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

/// What the installed Otzaria bundles: [reads] whether it has a catalogue at
/// all (`null` = unknown), [keyed] whether that one names a keyed set.
typedef BundledSemanticCatalog = ({bool? reads, bool keyed});

/// A leftover catalogue alone cannot prove support after an app downgrade.
Future<BundledSemanticCatalog> bundledSemanticCatalog(
  String? launchPath, {
  String? operatingSystem,
}) async {
  const unknown = (reads: null, keyed: false);
  final root = semanticCatalogAssetsRoot(
    launchPath,
    operatingSystem: operatingSystem,
  );
  if (root == null) return unknown;
  try {
    final manifest = File(p.join(root, 'AssetManifest.bin'));
    if (await manifest.length() > 4 * 1024 * 1024) return unknown;
    final bytes = await manifest.readAsBytes();
    if (bytes.length > 4 * 1024 * 1024) return unknown;
    final assets = const StandardMessageCodec().decodeMessage(
      ByteData.sublistView(bytes),
    );
    if (assets is! Map) return unknown;
    final entries = assets[_catalogAsset];
    if (entries is! List ||
        !entries.any(
          (entry) => entry is Map && entry['asset'] == _catalogAsset,
        )) {
      return (reads: false, keyed: false);
    }
    final catalog = File(p.joinAll([root, ..._catalogAsset.split('/')]));
    if (await catalog.length() > kSemanticCatalogMaxBytes) return unknown;
    final parsed = SemanticModelCatalog.parse(
      utf8.decode(await catalog.readAsBytes()),
    );
    return (reads: true, keyed: parsed.preferred?.isKeyed ?? false);
  } on Object {
    return unknown;
  }
}
