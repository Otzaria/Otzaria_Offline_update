import 'package:otzaria_manager/otzaria_manager.dart'
    show SemanticModelGeneration;

export 'package:otzaria_manager/otzaria_manager.dart'
    show SemanticModelGeneration;

/// The shape a per-machine record names. The catalogue's vectors are always
/// `windows`; `legacy` is only read back from old records.
enum SemanticVectorsFamily {
  legacy('legacy'),
  windows('windows');

  const SemanticVectorsFamily(this.id);

  /// The value stored in the per-machine record.
  final String id;

  static SemanticVectorsFamily? byId(Object? id) {
    for (final family in values) {
      if (family.id == id) return family;
    }
    return null;
  }
}

/// `identity.text` the bundled `otzaria_search_engine` accepts: its
/// `LINE_TEXT_VERSION` and the sidecar's key version. Move with that pin.
const kSemanticEngineText = (lineTextVersion: 4, keyVersion: 1);

/// What one machine's smart-search set looks like, as recorded on the drive.
class SemanticMachineState {
  const SemanticMachineState({
    required this.supportsWindows,
    required this.family,
    this.libraryVersion = 0,
    this.identityDigest = '',
    this.needsBase = false,
    this.generation,
    this.setGeneration,
  });

  final bool supportsWindows;

  /// `null` = nothing installed.
  final SemanticVectorsFamily? family;
  final int libraryVersion;
  final String identityDigest;

  /// A failed update needs a base; only a base install clears it.
  final bool needsBase;

  /// What an old record says; nothing reads it to decide a download.
  final SemanticModelGeneration? generation;
  final SemanticModelGeneration? setGeneration;

  Map<String, Object?> toJson() => {
    'supportsWindows': supportsWindows,
    'family': family?.id ?? 'none',
    'libraryVersion': libraryVersion,
    'identityDigest': identityDigest,
    'needsBase': needsBase,
    'generation': generation?.id ?? 'unknown',
    'setGeneration': ?setGeneration?.id,
  };

  static SemanticMachineState? fromJson(Object? json) {
    if (json is! Map ||
        json['supportsWindows'] is! bool ||
        json['libraryVersion'] is! int ||
        json['identityDigest'] is! String) {
      return null;
    }
    final family = SemanticVectorsFamily.byId(json['family']);
    if (family == null && json['family'] != 'none') return null;
    return SemanticMachineState(
      supportsWindows: json['supportsWindows'] as bool,
      family: family,
      libraryVersion: json['libraryVersion'] as int,
      identityDigest: json['identityDigest'] as String,
      needsBase: json['needsBase'] == true,
      generation: SemanticModelGeneration.byId(json['generation']),
      setGeneration: SemanticModelGeneration.byId(json['setGeneration']),
    );
  }
}

/// Which side must change before the published smart-search vectors install.
enum SemanticIncompatibilityReason {
  /// The vectors need a newer engine than this tool bundles.
  updateTool,

  /// The vectors fit this tool, but the target Otzaria is known not to read them.
  updateOtzaria,

  /// The vectors were built for an older engine than this tool bundles.
  republishAssets,

  /// The vectors fit this tool, but no version of the target Otzaria is known.
  otzariaUnproven,
}
