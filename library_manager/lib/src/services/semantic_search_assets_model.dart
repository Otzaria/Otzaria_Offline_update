part of 'semantic_search_assets.dart';

typedef SemanticAsset = ({String name, int size, String sha256});

/// The model and vectors the model catalogue recommends: where the model
/// lives, what it must be called, what the vectors' manifest must name.
class SemanticModelSpec {
  const SemanticModelSpec({
    required this.folder,
    required this.baseUrl,
    required this.familyId,
    required this.tokenizerChecksum,
    required this.chunkingIdentity,
    required this.files,
    required this.windowsIdentityJson,
    required this.releasePrefix,
  });

  factory SemanticModelSpec.fromProfile(SemanticCatalogProfile profile) =>
      SemanticModelSpec(
        folder: profile.folder,
        baseUrl: profile.baseUrl,
        familyId: profile.familyId,
        tokenizerChecksum: profile.tokenizerChecksum,
        chunkingIdentity: profile.chunkingIdentity,
        files: [
          for (final file in profile.files)
            (name: file.name, size: file.size, sha256: file.sha256),
        ],
        windowsIdentityJson: profile.identityJson,
        releasePrefix: profile.vectorReleasePrefix,
      );

  SemanticModelGeneration get generation => SemanticModelGeneration.catalog;

  /// The model folder beside the DB.
  final String folder;
  final String baseUrl;

  /// What a vectors manifest's `identity.model.family_id` must be.
  final String familyId;
  final String tokenizerChecksum;

  /// The UInt64 as its signed bit pattern.
  final int chunkingIdentity;

  /// The model files the catalogue lists, with their size and SHA-256.
  final List<SemanticAsset> files;

  /// The exact `model.json` text the engine is handed.
  final String windowsIdentityJson;

  /// The vectors release tag is this prefix plus the library tag.
  final String releasePrefix;
}

/// No vectors release (or none with a manifest yet) for this library version.
class SemanticNotPublishedException implements Exception {
  const SemanticNotPublishedException(this.version);

  final int version;

  @override
  String toString() =>
      AppL10n.strings.libraryDomain.semanticNotPublishedYet(version);
}

/// Published vectors the bundled engine would refuse (`identity.text`);
/// downloading again cannot help.
class SemanticEngineIncompatibleException implements Exception {
  const SemanticEngineIncompatibleException({
    required this.lineTextVersion,
    required this.keyVersion,
    SemanticIncompatibilityReason? reason,
  }) : _reason = reason;

  final int lineTextVersion;
  final int keyVersion;
  final SemanticIncompatibilityReason? _reason;

  /// The vectors were built for a newer engine than this tool bundles.
  bool get toolIsOlder =>
      lineTextVersion > kSemanticEngineText.lineTextVersion ||
      (lineTextVersion == kSemanticEngineText.lineTextVersion &&
          keyVersion > kSemanticEngineText.keyVersion);

  /// Which side must change; the target Otzaria's reasons are set explicitly.
  SemanticIncompatibilityReason get reason =>
      _reason ??
      (toolIsOlder
          ? SemanticIncompatibilityReason.updateTool
          : SemanticIncompatibilityReason.republishAssets);

  @override
  String toString() {
    final strings = AppL10n.strings.libraryDomain;
    return switch (reason) {
      SemanticIncompatibilityReason.updateTool =>
        strings.semanticIncompatibleUpdateTool,
      SemanticIncompatibilityReason.updateOtzaria =>
        strings.semanticIncompatibleUpdateOtzaria,
      SemanticIncompatibilityReason.republishAssets =>
        strings.semanticIncompatibleRepublish,
      SemanticIncompatibilityReason.otzariaUnproven =>
        strings.semanticIncompatibleOtzariaUnproven,
    };
  }
}

typedef SemanticEngineFactory =
    Future<SemanticVectorsEngine> Function(String workDir);

@visibleForTesting
Future<void> disposeSemanticEngineWork(
  SemanticVectorsEngine? engine,
  Directory work,
) async {
  engine?.dispose();
  // A Tantivy reload already running can outlive dispose and write its old path.
  // Moving our scratch directory first keeps that callback outside the deletion.
  late Directory retired;
  for (var attempt = 0; ; attempt++) {
    try {
      retired = await work.rename('${work.path}.retired');
      break;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          ![5, 32].contains(error.osError?.errorCode) ||
          attempt == 9) {
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
  await retired.delete(recursive: true);
}

/// A vector set as its `CURRENT`/`PREVIOUS` pointer files describe it.
class SemanticInstalledSet {
  const SemanticInstalledSet({
    required this.libraryVersion,
    required this.libraryReleaseTag,
    required this.identityDigest,
    required this.windows,
    this.familyId,
    this.chunkingIdentity,
  });

  final int libraryVersion;
  final String libraryReleaseTag;
  final String identityDigest;

  /// `.otzaria-windows-identity` names this set, as Otzaria requires.
  final bool windows;

  /// `identity.model.family_id` of `set.json`; `null` when it is not there.
  final String? familyId;
  final int? chunkingIdentity;
}

typedef SemanticEngineInfo = ({
  bool present,
  int libraryVersion,
  String identityDigest,
});

/// The engine calls an install needs; a seam so tests run without the
/// native library.
abstract interface class SemanticVectorsEngine {
  Future<SemanticEngineInfo> info(String vectorsDir);

  Future<void> verify(String vectorsDir);

  Future<({int libraryVersion, bool alreadyApplied})> install(
    SemanticVectorsInstallInput input, {
    bool Function()? isCancelled,
  });

  void dispose();
}

/// Why the model catalogue did not (fully) serve a check or a download.
enum SemanticCatalogIssue {
  /// The online refresh got no usable answer.
  unreachable,

  /// The online answer is not a valid catalogue.
  invalid,

  /// The online answer is older than the stored catalogue.
  older,

  /// The drive holds no catalogue and none could be fetched.
  missing,

  /// The stored catalogue no longer parses.
  storedInvalid,

  /// A valid catalogue recommends no model: smart search is not offered.
  noRecommendation,
}
