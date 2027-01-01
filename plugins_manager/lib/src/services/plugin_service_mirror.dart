import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:otzaria_downloads/otzaria_downloads.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;

import '../models/plugin_service.dart';
import '../models/plugin_sync_progress.dart';
import '../models/store_plugin.dart';
import 'plugin_build_check.dart';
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
      final info =
          PluginServiceInfo.fromJson(jsonDecode(await file.readAsString()));
      return info?.pluginId == pluginId ? info : null;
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
    if (!await FileSystemEntity.isLink(servicesDir) &&
        !await FileSystemEntity.isLink(dir.path) &&
        await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  static String fileName(ServiceInstallerFile f) =>
      '${f.os}-${f.arch}-${f.sha256}${p.extension(f.name).toLowerCase()}';

  /// Only the content-addressed file belonging to this plugin can be opened.
  Future<File?> existingFile(String id, ServiceInstallerFile installer) async {
    final relative = installer.localPath;
    if (!StorePlugin.isValidId(id) ||
        !PluginServiceInstaller.supportsFile(installer.name, installer.os) ||
        relative == null ||
        relative != '$id/${fileName(installer)}') {
      return null;
    }
    final path = absolutePath(relative);
    if (await FileSystemEntity.isLink(servicesDir) ||
        await FileSystemEntity.isLink(dirFor(id)) ||
        await FileSystemEntity.isLink(path)) {
      return null;
    }
    final stat = await File(path).stat();
    return stat.type == FileSystemEntityType.file && stat.size == installer.size
        ? File(path)
        : null;
  }

  static Future<bool> matchesDigest(File file, ServiceInstallerFile installer) {
    final path = file.path;
    final expected = installer.sha256;
    return Isolate.run(
        () async => await PluginBuildCheck.sha256Of(path) == expected);
  }
}

class PluginServiceSyncOutcome {
  const PluginServiceSyncOutcome({
    this.fetched = 0,
    this.failed = const [],
    this.failedPlugins = const {},
    this.cancelled = false,
    this.storageFailure,
  });

  /// כמה מתקינים ירדו בפועל.
  final int fetched;

  /// שמות התוספים ששירות שלהם לא ירד במלואו.
  final List<String> failed;
  final Map<String, String> failedPlugins;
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
    void Function(PluginSyncProgress progress)? onProgress,
  }) async {
    bool cancelled() => isCancelled?.call() ?? false;
    final strings = AppL10n.strings.pluginsDomain;
    var fetched = 0;
    final failed = <String, String>{};
    StorageFullException? storageFailure;

    final byId = {
      for (final plugin in plugins)
        if (plugin.hasValidId && plugin.hasService && !plugin.filteredOut)
          plugin.id: plugin,
    };
    if (plugins.isNotEmpty && !cancelled()) {
      final root = Directory(mirror.servicesDir);
      if (await root.exists() && !await FileSystemEntity.isLink(root.path)) {
        final obsolete = await root
            .list(followLinks: false)
            .where(
                (e) => e is Directory && !byId.containsKey(p.basename(e.path)))
            .toList();
        for (final entry in obsolete) {
          if (cancelled()) break;
          try {
            await entry.delete(recursive: true);
          } on FileSystemException {/* retry next sync */}
        }
      }
    }
    for (final plugin in byId.values) {
      if (cancelled()) break;
      try {
        onProgress?.call(PluginSyncProgress(
            phase: PluginSyncPhase.serviceDownload,
            message: strings.whatServiceInfo));
        final raw = await client.fetchServiceInfo(plugin.id);
        if (raw == null) {
          await mirror.remove(plugin.id);
          continue;
        }
        final remote = PluginServiceInfo.fromApi(plugin.id, raw);
        if (remote == null ||
            (plugin.pluginUid != null &&
                plugin.pluginUid != remote.serviceId)) {
          failed[plugin.id] = plugin.name;
          onWarning?.call(strings.serviceInfoUnreadable(plugin.name));
          continue;
        }
        final result = await _syncOne(remote, cancelled, onProgress);
        fetched += result.fetched;
        if (result.error != null && !cancelled()) {
          failed[plugin.id] = plugin.name;
          onWarning
              ?.call(strings.serviceDownloadFailed(plugin.name, result.error!));
        }
      } on PluginStoreShabbatException {
        rethrow;
      } catch (e) {
        if (isStorageFull(e)) {
          storageFailure =
              StorageFullException(dir: mirror.servicesDir, cause: e);
          break;
        }
        if (cancelled()) break;
        failed[plugin.id] = plugin.name;
        onWarning?.call(strings.serviceDownloadFailed(
            plugin.name, PluginStoreClient.describeError(e)));
      }
    }
    return PluginServiceSyncOutcome(
      fetched: fetched,
      failed: failed.values.toList(),
      failedPlugins: failed,
      cancelled: cancelled(),
      storageFailure: storageFailure,
    );
  }

  Future<({int fetched, String? error})> _syncOne(
    PluginServiceInfo remote,
    bool Function() cancelled,
    void Function(PluginSyncProgress progress)? onProgress,
  ) async {
    final id = remote.pluginId;
    final previous = await mirror.load(id);
    final dir = mirror.dirFor(id);
    if (await FileSystemEntity.isLink(mirror.servicesDir) ||
        await FileSystemEntity.isLink(dir)) {
      throw FileSystemException('Invalid service directory', dir);
    }
    final result = <ServiceInstallerFile>[];
    var fetched = 0;
    String? error;
    for (final installer in remote.current.installers) {
      if (cancelled()) return (fetched: fetched, error: null);
      // Keep the declared detection ports even without local installer bytes.
      final descriptor = installer.withLocalPath(null);
      final name = PluginServiceMirror.fileName(installer);
      final target = installer.withLocalPath('$id/$name');
      final file = await mirror.existingFile(id, target);
      if (file != null) {
        final modified = (await file.lastModified()).microsecondsSinceEpoch;
        final known = previous?.current.installers
            .where((f) =>
                f.localPath == target.localPath &&
                f.sha256 == target.sha256 &&
                f.verifiedModified == modified)
            .firstOrNull;
        if (known != null ||
            await PluginServiceMirror.matchesDigest(file, target)) {
          result.add(target.withLocalPath(target.localPath,
              verifiedModified: modified));
          continue;
        }
      }
      if (installer.os != hostOs) {
        result.add(descriptor);
        continue;
      }
      try {
        if (!PluginServiceInstaller.supportsFile(installer.name, hostOs)) {
          throw PluginServiceInstallException(AppL10n.strings.pluginsDomain
              .serviceInstallerUnsupported(installer.name));
        }
        final watch = Stopwatch()..start();
        var bytes = 0;
        final ext = p.extension(name);
        await Directory(dir).create(recursive: true);
        final dest = p.join(dir, p.basenameWithoutExtension(name));
        await client.downloadAsset(
          installer.downloadUrl,
          dest,
          preferredExt: ext,
          requiredExt: ext,
          expectedSize: installer.size,
          expectedSha256: installer.sha256,
          onBytesReceived: (count) {
            bytes += count;
            onProgress?.call(PluginSyncProgress(
                phase: PluginSyncPhase.serviceDownload,
                message: installer.name,
                current: bytes.clamp(0, installer.size),
                total: installer.size));
          },
          checkCancelled: () {
            if (cancelled()) {
              throw PluginStoreException(
                  AppL10n.strings.appDomain.downloadCancelled);
            }
          },
        );
        onProgress?.call(PluginSyncProgress(
            phase: PluginSyncPhase.pluginFinished,
            message: installer.name,
            bytes: bytes,
            elapsed: watch.elapsed));
        final modified =
            (await File(mirror.absolutePath(target.localPath!)).lastModified())
                .microsecondsSinceEpoch;
        fetched++;
        result.add(
            target.withLocalPath(target.localPath, verifiedModified: modified));
      } on PluginStoreShabbatException {
        rethrow;
      } catch (e) {
        if (isStorageFull(e)) rethrow;
        error = PluginStoreClient.describeError(e);
        result.add(descriptor);
      }
    }
    if (cancelled()) return (fetched: fetched, error: null);
    // Do not give an older installer the version/compatibility of a newer build.
    // Successfully staged files are content-addressed and reusable on retry.
    if (error == null ||
        previous == null ||
        previous.current.installers.every((f) => f.localPath == null)) {
      final next =
          remote.withCurrent(remote.current.copyWith(installers: result));
      if (previous != next) await mirror.save(next);
      if (error == null) {
        await _prune(dir, {
          for (final f in result)
            if (f.localPath != null) p.basename(f.localPath!),
        });
      }
    }
    return (fetched: fetched, error: error);
  }

  Future<void> _prune(String dir, Set<String> keep) async {
    await for (final entry in Directory(dir).list(followLinks: false)) {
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
