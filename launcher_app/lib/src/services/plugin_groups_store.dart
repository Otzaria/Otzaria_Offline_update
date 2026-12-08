import 'dart:convert';
import 'dart:io';

import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:path/path.dart' as p;

import 'json_state_store.dart';
import 'serial_queue.dart';

/// קבוצת תוספים ששמר המשתמש, לפי מזהי הקטלוג.
class PluginGroup {
  const PluginGroup({required this.name, required this.ids});

  final String name;
  final List<String> ids;
}

/// קבוצות התוספים השמורות. הן בהעדפות, ולכן נוסעות עם הכונן.
class PluginGroupsStore {
  PluginGroupsStore(String dir)
      : _path = p.absolute(p.join(dir, 'plugin_groups.json'));

  final String _path;
  late final JsonStateStore _store = JsonStateStore(_path);
  late final SerialQueue _queue = SerialQueue.forKey(
    p.normalize(Platform.isWindows ? _path.toLowerCase() : _path),
  );

  Future<List<PluginGroup>> load() async {
    final raw = (await _store.load())['groups'];
    if (raw is! List) return const [];
    final groups = <PluginGroup>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final name = entry['name'];
      final ids = entry['ids'];
      if (name is! String || name.trim().isEmpty || ids is! List) continue;
      groups.add(PluginGroup(
        name: name,
        ids: [
          for (final id in ids)
            if (id is String) id,
        ],
      ));
    }
    return groups;
  }

  /// שומר אטומית; בניגוד למצב עזר best-effort, כשל חייב להגיע למשתמש.
  Future<void> save(List<PluginGroup> groups) {
    final json = jsonEncode({
      'groups': [
        for (final group in groups) {'name': group.name, 'ids': group.ids},
      ],
    });
    return _queue.run(() async {
      await Directory(p.dirname(_path)).create(recursive: true);
      await writeStringAtomically(_path, json);
    });
  }
}
