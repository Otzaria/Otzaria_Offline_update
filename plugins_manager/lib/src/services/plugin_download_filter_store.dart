import 'dart:convert';
import 'dart:io';

import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:path/path.dart' as p;

import '../models/plugin_download_filter.dart';

/// קובץ הסינון שליד `catalog.json`. [pluginsDir] הוא `PluginMirrorStore.pluginsDir`.
class PluginDownloadFilterStore {
  const PluginDownloadFilterStore(this.pluginsDir);

  static const String fileName = 'download_filter.json';

  final String pluginsDir;

  String get path => p.join(pluginsDir, fileName);

  /// קובץ חסר או פגום = אין סינון. כשל קריאה בקובץ קיים זורק.
  Future<PluginDownloadFilter> load() async {
    final file = File(path);
    if (!await file.exists()) return PluginDownloadFilter.none;
    final text = await file.readAsString();
    try {
      return PluginDownloadFilter.fromJson(jsonDecode(text));
    } on FormatException {
      return PluginDownloadFilter.none;
    }
  }

  /// סינון לא פעיל מוחק את הקובץ — כך מכבים אותו.
  Future<void> save(PluginDownloadFilter filter) async {
    if (!filter.isActive) {
      final file = File(path);
      if (await file.exists()) await file.delete();
      return;
    }
    await Directory(pluginsDir).create(recursive: true);
    await writeStringAtomically(
      path,
      const JsonEncoder.withIndent('  ').convert(filter.toJson()),
    );
  }
}
