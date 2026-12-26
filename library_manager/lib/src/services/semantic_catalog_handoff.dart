import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import 'semantic_catalog_store.dart';
import 'semantic_model_catalog.dart';

/// Otzaria needs the descriptor beside its DB before a new family goes live.
class SemanticCatalogHandoff {
  SemanticCatalogHandoff(String dbPath)
    : _store = SemanticCatalogStore(p.dirname(dbPath), takesKeyed: true);

  final SemanticCatalogStore _store;

  Future<void> prepare(SemanticModelCatalog catalog) async {
    try {
      await _store.commit(catalog);
    } on FormatException {
      throw FormatException(
        AppL10n.strings.libraryDomain.semanticStatusDriveNotMatching,
      );
    }
  }

  bool isReady(SemanticModelCatalog catalog) {
    final preferred = catalog.preferred;
    if (preferred == null || _store.load() == null) return false;
    try {
      final cache = jsonDecode(File(_store.path).readAsStringSync());
      if (cache is! Map ||
          cache['migrationRevision'] is! int ||
          cache['history'] is! List) {
        return false;
      }
      final profiles = (jsonDecode(catalog.rawJson) as Map)['profiles'] as List;
      final expected = profiles.firstWhere(
        (raw) => raw is Map && raw['id'] == preferred.id,
      );
      return (cache['history'] as List).any(
        (entry) => const DeepCollectionEquality().equals(entry, expected),
      );
    } on Object {
      return false;
    }
  }
}
