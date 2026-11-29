/// מה יימחק מהכונן אם סינון ההורדה ייכנס לתוקף.
class PluginFilterImpact {
  const PluginFilterImpact(this.removed);

  final List<({String id, String name, int bytes})> removed;

  int get totalBytes => removed.fold(0, (sum, entry) => sum + entry.bytes);

  bool get isEmpty => removed.isEmpty;
}

/// המחיקות בפועל חורגות ממה שהמשתמש אישר.
class PluginFilterImpactChanged implements Exception {}
