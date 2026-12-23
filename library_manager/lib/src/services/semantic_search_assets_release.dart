part of 'semantic_search_assets.dart';

class _HttpFailure extends FormatException {
  const _HttpFailure(super.message);
}

class _CorruptLocalFile extends FormatException {
  const _CorruptLocalFile(super.message, this.path);

  final String path;
}

/// A published release that cannot be installed: re-fetching will not help.
typedef _Release = ({
  String releaseTag,
  Map<String, Map> assets,
  Map manifest,
  String digest,
  Object? notes,
});

typedef _DownloadJob = ({SemanticAsset file, String url, String dest});

typedef _Published = ({_Release release, String libraryTag, int version});

class _Unusable extends FormatException {
  const _Unusable(super.message);
}

/// A release that exists but carries no vectors manifest yet.
class _NoManifest extends FormatException {
  const _NoManifest(super.message);
}

class _Remote {
  _Remote({
    required this.releaseTag,
    required this.libraryTag,
    required this.to,
    required this.manifestName,
    required this.manifestBytes,
    required this.manifestSha256,
    required this.files,
    required this.urls,
    required this.identityDigest,
  });

  final String releaseTag;
  final String libraryTag;
  final int to;
  final String manifestName;
  final List<int> manifestBytes;
  final String manifestSha256;
  final List<SemanticAsset> files;
  final Map<String, String> urls;
  final String identityDigest;

  SemanticAsset get manifest =>
      (name: manifestName, size: manifestBytes.length, sha256: manifestSha256);
}

/// `semantic.json`: what the mirror holds for one library tag.
class _Meta {
  const _Meta({
    required this.releasePrefix,
    required this.libraryTag,
    required this.libraryVersion,
    required this.base,
    required this.identityDigest,
    this.vectorsFolder = 'vectors',
  });

  /// The catalogue's vectors prefix this base was published under.
  final String releasePrefix;
  final String libraryTag;
  final int libraryVersion;
  final SemanticAsset base;
  final String identityDigest;
  final String vectorsFolder;

  String get releaseTag => '$releasePrefix$libraryTag';

  // Old launchers read only the top-level tag and version.
  Map<String, Object?> toJson() => {
    'generation': SemanticModelGeneration.catalog.id,
    'family': SemanticVectorsFamily.windows.id,
    'kind': 'base',
    'releasePrefix': releasePrefix,
    'libraryTag': libraryTag,
    'libraryVersion': libraryVersion,
    'identityDigest': identityDigest,
    'vectorsFolder': vectorsFolder,
    'base': {'name': base.name, 'size': base.size, 'sha256': base.sha256},
  };
}

class _LoadedUnit {
  const _LoadedUnit({
    required this.manifest,
    required this.files,
    required this.segmentSize,
    required this.identityDigest,
  });

  final SemanticAsset manifest;
  final List<SemanticAsset> files;
  final int segmentSize;
  final String identityDigest;
}
