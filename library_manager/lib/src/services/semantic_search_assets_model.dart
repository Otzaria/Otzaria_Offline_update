part of 'semantic_search_assets.dart';

typedef SemanticAsset = ({String name, int size, String sha256});

/// The model and vectors a model catalogue recommends: where the model
/// lives, what it must be called, what the vectors' manifest must name.
class SemanticModelSpec {
  const SemanticModelSpec({
    required this.folder,
    required this.baseUrl,
    required this.familyId,
    required this.chunkingIdentity,
    required this.files,
    required this.releasePrefix,
  });

  factory SemanticModelSpec.fromProfile(SemanticCatalogProfile profile) =>
      SemanticModelSpec(
        folder: profile.folder,
        baseUrl: profile.baseUrl,
        familyId: profile.familyId,
        chunkingIdentity: profile.chunkingIdentity,
        files: [
          for (final file in profile.files)
            (name: file.name, size: file.size, sha256: file.sha256),
        ],
        releasePrefix: profile.vectorReleasePrefix,
      );

  /// The model folder on the drive, and beside the DB.
  final String folder;
  final String baseUrl;

  /// What a vectors manifest's `identity.model.family_id` must be.
  final String familyId;

  /// The UInt64 as its signed bit pattern.
  final int chunkingIdentity;

  /// The model files the catalogue lists, with their size and SHA-256.
  final List<SemanticAsset> files;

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
