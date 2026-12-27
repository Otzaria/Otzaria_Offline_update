part of 'semantic_search_assets.dart';

class _HttpFailure extends FormatException {
  const _HttpFailure(super.message);
}

typedef _Release = ({
  String releaseTag,
  Map<String, Map> assets,
  Map manifest,
  String digest,
  Object? notes,
});

typedef _DownloadJob = ({SemanticAsset file, String url, String dest});

/// A release that exists but carries no vectors manifest yet.
class _NoManifest extends FormatException {
  const _NoManifest(super.message);
}
