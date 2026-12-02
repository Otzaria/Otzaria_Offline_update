import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'atomic_file.dart';
import 'semantic_model_catalog.dart';

enum SemanticCatalogRefresh {
  /// A newer valid catalogue replaced the stored one.
  updated,

  /// The stored catalogue is already this revision.
  unchanged,

  /// The network or the server did not answer; nothing changed.
  unreachable,

  /// The answer is not a valid catalogue, or contradicts the stored revision.
  invalid,

  /// The answer's revision is below the stored one.
  older,
}

/// What [SemanticCatalogStore.fetch] found; [candidate] is set only for
/// [SemanticCatalogRefresh.updated] and is not stored yet.
class SemanticCatalogFetch {
  const SemanticCatalogFetch(this.outcome, [this.candidate]);

  final SemanticCatalogRefresh outcome;
  final SemanticModelCatalog? candidate;
}

/// The catalogue as the drive holds it. A refresh replaces the stored file only
/// with a valid catalogue of a higher revision; every other outcome keeps it.
class SemanticCatalogStore {
  SemanticCatalogStore(
    this.directory, {
    http.Client? client,
    Uri? url,
    this.timeout = const Duration(seconds: 30),
  }) : _client = client,
       url = url ?? Uri.parse(kSemanticCatalogUrl);

  static const fileName = 'semantic-model-catalog.json';

  final String directory;
  final Uri url;
  final Duration timeout;
  final http.Client? _client;

  String get path => p.join(directory, fileName);

  /// A catalogue file is there, whether or not it is valid.
  bool get exists => File(path).existsSync();

  /// `null` when there is no stored catalogue or it no longer parses.
  SemanticModelCatalog? load() {
    try {
      return SemanticModelCatalog.parse(File(path).readAsStringSync());
    } on Object {
      return null;
    }
  }

  /// Asks the server and judges the answer against the stored catalogue,
  /// writing nothing.
  Future<SemanticCatalogFetch> fetch() async {
    final client = _client ?? http.Client();
    try {
      final String body;
      try {
        final bytes = await _read(client);
        if (bytes == null) {
          return const SemanticCatalogFetch(SemanticCatalogRefresh.unreachable);
        }
        final text = utf8.decode(bytes);
        body = text.startsWith('﻿') ? text.substring(1) : text;
      } on FormatException {
        return const SemanticCatalogFetch(SemanticCatalogRefresh.invalid);
      } on Object {
        return const SemanticCatalogFetch(SemanticCatalogRefresh.unreachable);
      }
      final SemanticModelCatalog fetched;
      try {
        fetched = SemanticModelCatalog.parse(body);
      } on Object {
        return const SemanticCatalogFetch(SemanticCatalogRefresh.invalid);
      }
      final stored = load();
      if (stored != null) {
        if (fetched.revision < stored.revision) {
          return const SemanticCatalogFetch(SemanticCatalogRefresh.older);
        }
        if (fetched.revision == stored.revision) {
          return SemanticCatalogFetch(
            fetched.rawJson == stored.rawJson
                ? SemanticCatalogRefresh.unchanged
                : SemanticCatalogRefresh.invalid,
          );
        }
      }
      return SemanticCatalogFetch(SemanticCatalogRefresh.updated, fetched);
    } finally {
      if (_client == null) client.close();
    }
  }

  /// The body, or `null` for a status other than 200 or a body over the limit;
  /// an oversized body is abandoned as soon as it shows.
  Future<List<int>?> _read(http.Client client) async {
    final response = await client
        .send(http.Request('GET', url))
        .timeout(timeout);
    final declared = response.contentLength;
    if (response.statusCode != 200 ||
        (declared != null && declared > kSemanticCatalogMaxBytes)) {
      return null;
    }
    final bytes = <int>[];
    await for (final chunk in response.stream.timeout(timeout)) {
      bytes.addAll(chunk);
      if (bytes.length > kSemanticCatalogMaxBytes) return null;
    }
    return bytes;
  }

  Future<void> commit(SemanticModelCatalog catalog) async {
    await Directory(directory).create(recursive: true);
    await writeStringAtomically(path, catalog.rawJson);
  }

  Future<SemanticCatalogRefresh> refresh() async {
    final result = await fetch();
    final candidate = result.candidate;
    if (candidate != null) await commit(candidate);
    return result.outcome;
  }
}
