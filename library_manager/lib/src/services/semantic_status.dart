/// What this tool can say about smart search on this computer. It never
/// installs it: an Otzaria that reads the drive's files does, by itself.
enum SmartSearchState {
  /// Nothing to do: not set up here, or Otzaria takes it from the drive.
  notInUse,

  /// The drive's files are for a newer Otzaria than the installed one.
  unsupported,

  /// The check did not run or failed: never "up to date".
  unverified,
}

/// The drive's set that the installed Otzaria can install by itself. [id] names
/// its files and the app: an answer Otzaria gave for it holds until one changes.
typedef SmartSearchDriveSet = ({String id, bool installed});

class SmartSearchStatus {
  const SmartSearchStatus(this.state, {this.error, this.driveSet});

  final SmartSearchState state;
  final Object? error;

  /// `null` when there is nothing for Otzaria to take, or that is not certain.
  final SmartSearchDriveSet? driveSet;

  /// The only state in which nothing remains to do.
  bool get allClear => state == SmartSearchState.notInUse;

  @override
  String toString() => 'SmartSearchStatus(${state.name}, $error, $driveSet)';
}
