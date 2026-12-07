import 'dart:convert';
import 'dart:io';

import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import '../models/plugin_service.dart';
import '../models/store_plugin.dart';
import 'plugin_mirror_store.dart';
import 'plugin_service_installer.dart';
import 'plugin_store_client.dart';

/// `<mirror>/plugins/services/<pluginId>/{service.json, <os>-<arch>-<name>}`,
/// מחוץ ל-`files/` כדי שגיזום הקטלוג לא ייגע בהם.
class PluginServiceMirror {
  const PluginServiceMirror(this.store);

  final PluginMirrorStore store;

  static const String manifestFileName = 'service.json';

  String get servicesDir => p.join(store.pluginsDir, 'services');

  String dirFor(String pluginId) {
    if (!StorePlugin.isValidId(pluginId)) {
      throw ArgumentError.value(pluginId, 'pluginId');
    }
    return p.join(servicesDir, pluginId);
  }

  String absolutePath(String relativePath) =>
      PluginMirrorStore.resolveAgainst(servicesDir, relativePath);

  Future<PluginServiceInfo?> load(String pluginId) async {
    try {
      final file = File(p.join(dirFor(pluginId), manifestFileName));
      if (!await file.exists()) return null;
      return PluginServiceInfo.fromJson(jsonDecode(await file.readAsString()));
    } catch (_) {
      return null;
    }
  }

  Future<void> save(PluginServiceInfo info) async {
    await Directory(dirFor(info.pluginId)).create(recursive: true);
    await writeStringAtomically(
      p.join(dirFor(info.pluginId), manifestFileName),
      const JsonEncoder.withIndent('  ').convert(info.toJson()),
    );
  }

  Future<void> remove(String pluginId) async {
    final dir = Directory(dirFor(pluginId));
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  /// הקובץ שירד וקיים בפועל בגודל הנכון, או `null`.
  Future<File?> existingFile(ServiceInstallerFile installer) async {
    final path = installer.localPath;
    if (path == null || !PluginMirrorStore.isSafeRelative(path)) return null;
    final file = File(absolutePath(path));
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) return null;
    return installer.size <= 0 || stat.size == installer.size ? file : null;
  }
}

class PluginServiceSyncOutcome {
  const PluginServiceSyncOutcome({
    this.fetched = 0,
    this.failed = const [],
    this.cancelled = false,
    this.storageFailure,
  });

  /// כמה מתקינים ירדו בפועל.
  final int fetched;

  /// שמות התוספים ששירות שלהם לא ירד במלואו.
  final List<String> failed;
  final bool cancelled;

  /// הכונן התמלא; ההורדה נעצרה.
  final StorageFullException? storageFailure;
}

/// מוריד מתקיני שירות של תוספים עם `hasService`, **למערכת ההפעלה של המחשב
/// הזה בלבד** ([hostOs]). כשל בשירות אחד אינו עוצר את הסנכרון.
class PluginServiceSync {
  PluginServiceSync({
    required this.client,
    required this.mirror,
    String? hostOs,
  }) : hostOs = hostOs ?? Platform.operatingSystem;

  final PluginStoreClient client;
  final PluginServiceMirror mirror;
  final String hostOs;

  Future<PluginServiceSyncOutcome> sync(
    Iterable<StorePlugin> plugins, {
    bool Function()? isCancelled,
    void Function(String message)? onWarning,
  }) async {
    bool cancelled() => isCancelled?.call() ?? false;
    final strings = AppL10n.strings.pluginsDomain;
    var fetched = 0;
    final failed = <String>[];
    StorageFullException? storageFailure;

    for (final plugin in plugins) {
      if (cancelled()) break;
      if (!plugin.hasValidId || plugin.filteredOut) continue;
      if (!plugin.hasService) {
        await _removeStale(plugin.id);
        continue;
      }
      try {
        final raw = await client.fetchServiceInfo(plugin.id);
        if (raw == null) continue;
        final remote = PluginServiceInfo.fromApi(plugin.id, raw);
        if (remote == null) {
          failed.add(plugin.name);
          onWarning?.call(strings.serviceInfoUnreadable(plugin.name));
          continue;
        }
        final result = await _syncOne(remote, cancelled);
        fetched += result.fetched;
        if (!result.complete && !cancelled()) failed.add(plugin.name);
      } on PluginStoreShabbatException {
        rethrow;
      } catch (e) {
        if (isStorageFull(e)) {
          storageFailure =
              StorageFullException(dir: mirror.servicesDir, cause: e);
          break;
        }
        if (cancelled()) break;
        failed.add(plugin.name);
        onWarning?.call(
          strings.serviceDownloadFailed(
            plugin.name,
            PluginStoreClient.describeError(e),
          ),
        );
      }
    }
    return PluginServiceSyncOutcome(
      fetched: fetched,
      failed: failed,
      cancelled: cancelled(),
      storageFailure: storageFailure,
    );
  }

  /// תוסף שאינו עוד "דורש שירות" לא משאיר מתקינים על הכונן.
  Future<void> _removeStale(String pluginId) async {
    try {
      await mirror.remove(pluginId);
    } catch (_) {}
  }

  Future<({int fetched, bool complete})> _syncOne(
    PluginServiceInfo remote,
    bool Function() cancelled,
  ) async {
    final previous = await mirror.load(remote.pluginId);
    final wanted = remote.current.forOs(hostOs);
    final dir = mirror.dirFor(remote.pluginId);
    await Directory(dir).create(recursive: true);

    final result = <ServiceInstallerFile>[];
    var fetched = 0;
    var complete = true;
    for (final installer in wanted) {
      if (cancelled()) {
        complete = false;
        break;
      }
      final name = _safeName(installer);
      final relative = '${remote.pluginId}/$name';
      final target = installer.withLocalPath(relative);

      final known = previous?.current.installers
          .where((f) => f.os == installer.os && f.arch == installer.arch)
          .firstOrNull;
      final reusable = known != null &&
          known.name == installer.name &&
          known.downloadUrl == installer.downloadUrl &&
          known.size == installer.size &&
          await mirror.existingFile(known.withLocalPath(relative)) != null;
      if (reusable) {
        result.add(target);
        continue;
      }

      if (!PluginServiceInstaller.supportsFile(name, hostOs)) {
        complete = false;
        continue;
      }
      final ext = p.extension(name).toLowerCase();
      final destNoExt = p.join(dir, p.basenameWithoutExtension(name));
      try {
        await client.downloadAsset(
          installer.downloadUrl,
          destNoExt,
          preferredExt: ext,
          requiredExt: ext,
          expectedSize: installer.size > 0 ? installer.size : null,
          checkCancelled: () {
            if (cancelled()) {
              throw PluginStoreException(
                AppL10n.strings.appDomain.downloadCancelled,
              );
            }
          },
        );
        fetched++;
        result.add(target);
      } catch (e) {
        if (isStorageFull(e)) rethrow;
        complete = false;
        if (cancelled()) break;
      }
    }

    // כשל או ביטול לא מוחקים מתקין תקין שכבר היה בכונן.
    for (final old
        in previous?.current.forOs(hostOs) ?? const <ServiceInstallerFile>[]) {
      final covered = result.any((f) => f.os == old.os && f.arch == old.arch);
      if (!covered && await mirror.existingFile(old) != null) result.add(old);
    }
    await mirror.save(
      remote.withCurrent(remote.current.copyWith(installers: result)),
    );
    if (complete) {
      await _prune(dir, {for (final f in result) p.basename(f.localPath!)});
    }
    return (fetched: fetched, complete: complete);
  }

  /// שם קובץ בטוח: מערכת ומעבד בראשו, ושם מהאתר שנוקה ממה שאינו שם קובץ.
  static String _safeName(ServiceInstallerFile f) {
    final base = p.basename(f.name.replaceAll('\\', '/'));
    final clean = base.replaceAll(RegExp(r'[^A-Za-z0-9._+-]'), '_');
    return '${f.os}-${f.arch}-$clean';
  }

  Future<void> _prune(String dir, Set<String> keep) async {
    await for (final entry in Directory(dir).list()) {
      if (entry is! File) continue;
      final name = p.basename(entry.path);
      if (name == PluginServiceMirror.manifestFileName || keep.contains(name)) {
        continue;
      }
      if (name.contains('.download') || name.contains('.seg-')) continue;
      try {
        await entry.delete();
      } catch (_) {}
    }
  }
}
