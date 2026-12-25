import 'package:otzaria_l10n/otzaria_l10n.dart';

/// What the smart-search check can honestly say. Only [installedVerified]
/// means "nothing to do"; every other state names who has to act.
enum SmartSearchState {
  /// Matching data is installed and was checked against the installed app.
  installedVerified,

  /// Matching material is on the drive and installing it is the next step.
  readyOnDrive,

  /// The drive holds material the installed Otzaria cannot use (other
  /// generation, shape or version).
  driveNotMatching,

  /// The drive holds nothing usable: a download on a connected computer.
  needsDriveDownload,

  /// This tool, or the installed Otzaria, cannot be matched to any data.
  unsupported,

  /// The check did not run, failed, or found no proof either way.
  unverified,

  /// Some parts are right and others are not.
  partial,

  /// Smart search is not set up here and nothing offers it.
  notInUse,
}

enum SmartSearchReason {
  none,

  /// The drive has no smart-search data for this library version.
  driveEmpty,

  /// The drive has a `semantic.json` this tool cannot (fully) read.
  driveUnreadable,

  /// The drive's data is for a newer library version.
  driveOlderVersion,

  /// The drive's files are missing, damaged or not fully downloaded.
  driveIncomplete,

  /// The drive holds another model than the catalogue recommends.
  driveOtherGeneration,

  /// The published vectors cannot be read by the bundled engine.
  engineIncompatible,

  /// The installed Otzaria is too old, or unproven, for these vectors.
  appCannotRead,

  /// The check threw.
  checkFailed,

  /// A needed part is not installed (see [SmartSearchStatus.missing]).
  partsMissing,

  /// Installed, but the set or model disagree with the app after install.
  verificationFailed,
}

enum SmartSearchPart { model, vectors, preferences }

class SmartSearchStatus {
  const SmartSearchStatus({
    required this.state,
    this.reason = SmartSearchReason.none,
    this.missing = const {},
    this.present = const {},
    this.incompatibility,
    this.error,
    this.proofKey = '',
    this.otzariaCanUpdate = false,
  });

  final SmartSearchState state;
  final SmartSearchReason reason;

  /// Parts that are not (correctly) installed.
  final Set<SmartSearchPart> missing;

  /// Parts that are installed and match.
  final Set<SmartSearchPart> present;
  final Object? incompatibility;
  final Object? error;

  /// Changes when the app, generation, vector identity or the drive's data
  /// change; a cached "all clear" is only valid for the same key.
  final String proofKey;

  /// Only the vectors are behind, an installed set of the drive's family is
  /// older than its base: what Otzaria's own update accepts.
  final bool otzariaCanUpdate;

  /// The only state in which nothing remains to do.
  bool get allClear =>
      state == SmartSearchState.installedVerified ||
      state == SmartSearchState.notInUse;

  /// Installing from the drive would help now.
  bool get installable => state == SmartSearchState.readyOnDrive;

  /// A download on a connected computer is what is needed.
  bool get needsDownload =>
      state == SmartSearchState.needsDriveDownload ||
      state == SmartSearchState.driveNotMatching;

  SmartSearchStatus copyWith({
    SmartSearchState? state,
    SmartSearchReason? reason,
    Object? incompatibility,
    Object? error,
    Set<SmartSearchPart>? missing,
    Set<SmartSearchPart>? present,
  }) => SmartSearchStatus(
    state: state ?? this.state,
    reason: reason ?? this.reason,
    missing: missing ?? this.missing,
    present: present ?? this.present,
    incompatibility: incompatibility ?? this.incompatibility,
    error: error ?? this.error,
    proofKey: proofKey,
    otzariaCanUpdate: otzariaCanUpdate,
  );

  /// A user-facing sentence for the states that need one; `null` when
  /// [state] says it all.
  String? get message {
    // A damaged drive: downloading again cannot help until it is repaired.
    if (error case final StorageCorruptException damaged) return '$damaged';
    final strings = AppL10n.strings.libraryDomain;
    return switch (reason) {
      SmartSearchReason.driveOtherGeneration ||
      SmartSearchReason.driveIncomplete ||
      SmartSearchReason.driveEmpty => strings.semanticStatusDriveNotMatching,
      SmartSearchReason.driveOlderVersion =>
        strings.semanticStatusDriveOtherVersion,
      SmartSearchReason.driveUnreadable =>
        strings.semanticStatusDriveUnreadable,
      SmartSearchReason.verificationFailed =>
        strings.semanticStatusVerificationFailed,
      _ => null,
    };
  }

  @override
  String toString() =>
      'SmartSearchStatus($state, $reason, missing=${missing.map((p) => p.name).join(',')})';
}

/// The result of installing: what was verified afterwards.
class SmartSearchInstallOutcome {
  const SmartSearchInstallOutcome({
    required this.baseInstalled,
    required this.status,
  });

  /// A base (not a chain) was written.
  final bool baseInstalled;

  /// Re-checked against the installed app after the write; a successful
  /// write alone is not "done".
  final SmartSearchStatus status;
}

/// Thrown after an install whose result does not match what the installed
/// Otzaria reads.
class SmartSearchVerificationException implements Exception {
  const SmartSearchVerificationException(this.status);

  final SmartSearchStatus status;

  @override
  String toString() =>
      status.message ??
      AppL10n.strings.libraryDomain.semanticStatusVerificationFailed;
}
