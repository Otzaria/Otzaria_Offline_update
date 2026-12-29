import 'dart:async';

import 'dart:io';

import 'package:plugins_manager/plugins_manager.dart' show StorePlugin;

import '../flows/update_here_flow.dart';
import '../services/mirror_download_undo.dart';
import '../settings/app_settings.dart';
import '../shell/shell_tasks.dart' show PluginDelivery, PluginDeliveryState;
import 'auto_install_flow.dart';
import 'cancelled_download_refresh.dart';
import 'defender_module_controller.dart';
import 'download_plan.dart';
import 'launcher_update_controller.dart';
import 'launcher_update_flow.dart';
import 'library_module_controller.dart';
import 'mirror_download_flow.dart';
import 'otzaria_module_controller.dart';
import 'plugins_module_controller.dart';

class OtzariaModulePort
    implements AppMirrorModule, AutoInstallApp, UpdateHereApp {
  OtzariaModulePort(this._otzaria, {this.onInstalled});

  final OtzariaModuleController _otzaria;
  final Future<void> Function()? onInstalled;

  @override
  bool get hasStaleFullPackage => _otzaria.hasStaleFullPackage;

  @override
  OnlineProof get onlineProof => OnlineProof(
        checkedAt: _otzaria.onlineCheckedAt,
        error: _otzaria.onlineCheckError,
        hasUpdate: _otzaria.hasOnlineUpdate,
      );

  @override
  Future<void> download({required bool Function() isCancelled}) =>
      _otzaria.download(isCancelled: isCancelled);

  @override
  bool get downloadFailed => _otzaria.downloadError != null;

  @override
  bool get storageFull => _otzaria.downloadStorageFull;

  @override
  bool get isInstalled => _otzaria.currentVersion != null;

  @override
  bool get hasUpdateAvailable =>
      _otzaria.status == OtzariaModuleStatus.updateAvailable;

  @override
  Future<void> install({required bool useWizard}) =>
      _otzaria.install(useWizard: useWizard);

  @override
  bool get elevatedAsOtherUser => _otzaria.elevatedAsOtherUser;

  /// התהליך רץ בחשבון המנהל, ולכן זה שמו.
  @override
  String? get adminAccount =>
      Platform.isWindows ? Platform.environment['USERNAME'] : null;

  @override
  String? get versionToInstall => _otzaria.latestVersion;

  @override
  String? get errorMessage => _otzaria.errorMessage ?? _otzaria.noticeMessage;

  @override
  bool get needsElevation => _otzaria.needsElevation;

  @override
  bool get canReinstall => _otzaria.status == OtzariaModuleStatus.upToDate;

  @override
  void stopWaiting() => _otzaria.stopWaitingForSetup();

  @override
  Future<AppInstallOutcome> installWithWizard({
    bool cleanInstall = false,
  }) async {
    _otzaria.lastInstallResult = null;
    await _otzaria.install(cleanInstall: cleanInstall);
    if (_otzaria.lastInstallResult == OtzariaInstallResult.installed) {
      await onInstalled?.call();
    }
    return switch (_otzaria.lastInstallResult) {
      OtzariaInstallResult.installed => AppInstallOutcome.installed,
      OtzariaInstallResult.cancelled => AppInstallOutcome.cancelled,
      OtzariaInstallResult.wizardStillOpen => AppInstallOutcome.stillOpen,
      OtzariaInstallResult.failed || null => AppInstallOutcome.failed,
    };
  }
}

class LibraryModulePort
    implements LibraryMirrorModule, AutoInstallLibrary, UpdateHereLibrary {
  LibraryModulePort(this._library);

  final LibraryModuleController _library;

  @override
  bool get hasBlockedLibrary => _library.newerLibraryNeedsOtzaria != null;

  @override
  bool get shouldOfferSemanticDownload => _library.shouldOfferSemanticDownload;

  @override
  Future<bool> refreshOnlineSemantic() => _library.refreshOnlineSemantic();

  @override
  bool get personalUpdateMode => _library.personalUpdateMode;

  @override
  OnlineProof get libraryOnlineProof => OnlineProof(
        checkedAt: _library.onlineCheckedAt,
        error: _library.onlineLibraryProofError,
        hasUpdate: _library.libraryDownloadPending,
      );

  @override
  Future<void> download({
    required bool includeSemanticSearch,
    required bool Function() isCancelled,
  }) =>
      _library.download(
        includeSemanticSearch: includeSemanticSearch,
        isCancelled: isCancelled,
      );

  @override
  bool get downloadFailed => _library.downloadError != null;

  @override
  bool get storageFull => _library.downloadStorageFull;

  @override
  bool get downloadNeedsRetry =>
      _library.downloadNeedsRetry ||
      _library.onlineCheckedAt == null ||
      _library.onlinePendingCompanions.isNotEmpty ||
      _library.onlineCompanionsCheckError != null;

  @override
  void startDownloadSizeProbe() => unawaited(_library.probeDownloadSize());

  @override
  void clearDownloadSizeProbe() => _library.clearDownloadSizeProbe();

  @override
  bool get isFreshInstall => _library.isFreshInstall;

  @override
  bool get hasUpdateAvailable =>
      _library.status == LibraryModuleStatus.updateAvailable;

  @override
  bool get companionsOnly => _library.companionsOnly;

  @override
  bool get smartSearchOnly => _library.smartSearchOnly;

  @override
  bool get awaitsAppUpdate => _library.awaitsOtzariaUpdate;

  @override
  bool get semanticWaitsForApp => _library.semanticWaitsForApp;

  @override
  Future<void> update() => _library.update();

  @override
  Future<bool> recheck() async {
    await _library.checkForUpdate(fresh: true);
    return switch (_library.status) {
      LibraryModuleStatus.error || LibraryModuleStatus.needsManualPath => false,
      _ => true,
    };
  }

  @override
  Future<bool> canHandOffToOtzaria() => _library.canUpdateViaOtzaria();

  @override
  void stopWaitingForOtzaria() => _library.stopWaitingForOtzaria();

  @override
  Future<LibraryHandoffEnd> handOffToOtzaria({
    bool laterWorkReadsDrive = false,
    void Function(bool released)? onDriveReleased,
  }) =>
      _library.updateViaOtzaria(
        laterWorkReadsDrive: laterWorkReadsDrive,
        onDriveReleased: onDriveReleased,
      );

  @override
  String? get semanticNote => _library.semanticNote;

  @override
  int? get targetVersion => _library.targetVersion;

  @override
  String? get errorMessage => _library.errorMessage;

  @override
  bool get needsElevation => _library.needsElevation;

  @override
  bool get canApplyFull => _library.canRetryWithFullDownload;

  @override
  ({int low, int high})? applyEstimate({bool full = false}) =>
      _library.applyEstimateFor(fullDownload: full);

  @override
  Future<LibraryApplyResult> apply() async {
    await _library.update();
    return _applyResult;
  }

  @override
  Future<LibraryApplyResult> applyFull() async {
    await _library.updateWithFullDownload();
    return _applyResult;
  }

  /// מה שקובע הוא שההחלה הגיעה לסופה; רק הערה מוכרת הופכת אותה ל"עם הערה".
  LibraryApplyResult get _applyResult => !_library.lastApplyCompleted
      ? LibraryApplyResult.failed
      : _library.applyNote == null
          ? LibraryApplyResult.applied
          : LibraryApplyResult.appliedWithNote;

  @override
  String? get applyNote => _library.applyNote;
}

class PluginsModulePort implements PluginsMirrorModule, UpdateHerePlugins {
  PluginsModulePort(this._plugins);

  final PluginsModuleController _plugins;

  @override
  OnlineProof get catalogOnlineProof => OnlineProof(
        checkedAt: _plugins.onlineCheckedAt,
        error: _plugins.onlineCheckError,
        hasUpdate: _plugins.hasCatalogOnlineUpdate,
      );

  @override
  OnlineProof get storeAppOnlineProof => OnlineProof(
        checkedAt: _plugins.storeAppCheckedAt,
        error: _plugins.storeAppCheckError,
        hasUpdate: _plugins.hasStoreAppOnlineUpdate,
      );

  @override
  Future<void> sync({required bool Function() isCancelled}) =>
      _plugins.sync(isCancelled: isCancelled, forDownload: true);

  @override
  Future<void> syncStoreApp() => _plugins.syncStoreApp();

  @override
  bool get lastSyncFailed => _plugins.lastSyncFailed;

  @override
  bool get storageFull => _plugins.storageFull;

  @override
  List<String> get deliverableUpdates =>
      [for (final plugin in _plugins.deliverableUpdates) plugin.name];

  @override
  Future<void> deliver(void Function(List<PluginDelivery> rows) onRow) async {
    await _plugins.refreshAppVersion();
    final targets = _plugins.deliverableUpdates;
    final states = {
      for (final plugin in targets) plugin.id: PluginDeliveryState.waiting,
    };
    List<PluginDelivery> rows() => [
          for (final StorePlugin plugin in targets)
            PluginDelivery(plugin.name, states[plugin.id]!),
        ];
    onRow(rows());
    if (targets.isEmpty) return;
    await _plugins.deliverUpdates(
      plugins: targets,
      onDelivered: (plugin, result) {
        states[plugin.id] = result.success
            ? PluginDeliveryState.sent
            : PluginDeliveryState.failed;
        onRow(rows());
      },
    );
  }
}

class DefenderModulePort implements DefenderMirrorModule {
  DefenderModulePort(this._defender);

  final DefenderModuleController _defender;

  @override
  bool isDue(AppSettings s) => _defender.isDue(s);

  @override
  Future<void> ensureLoaded() => _defender.ensureLoaded();

  @override
  Future<void> download(
    AppSettings s, {
    required bool Function() isCancelled,
  }) =>
      _defender.download(s, isCancelled: isCancelled);

  @override
  bool get downloadFailed => _defender.downloadFailed;

  @override
  bool get storageFull => _defender.storageFull;
}

class LauncherUpdatePort implements LauncherUpdateTarget {
  LauncherUpdatePort(this._launcher);

  final LauncherUpdateController _launcher;

  @override
  bool get isDownloading => _launcher.isDownloading;

  @override
  bool get isInstalling => _launcher.isInstalling;

  @override
  bool get hasUpdateReady => _launcher.hasUpdateReady;

  @override
  bool get canInstall => _launcher.canInstall;

  @override
  String? get downloadedVersion => _launcher.downloadedVersion;

  @override
  String? get errorMessage => _launcher.errorMessage;

  @override
  Future<void> checkForUpdate() => _launcher.checkForUpdate();

  @override
  Future<bool> download() => _launcher.download();

  @override
  Future<bool> install() => _launcher.install();
}

class CancelledDownloadRollback implements DownloadRollback {
  CancelledDownloadRollback._(
    this._undo,
    this._before,
    this._dirs, {
    required OtzariaModuleController otzaria,
    required LibraryModuleController library,
    required PluginsModuleController plugins,
    DefenderModuleController? defender,
  })  : _otzaria = otzaria,
        _library = library,
        _plugins = plugins,
        _defender = defender;

  static Future<CancelledDownloadRollback> capture({
    required OtzariaModuleController otzaria,
    required LibraryModuleController library,
    required PluginsModuleController plugins,
    required Map<MirrorComponent, List<String>> mirrorDirs,
    DefenderModuleController? defender,
  }) async {
    final before = OnlineAnswersBeforeDownload.capture(
      library: library,
      plugins: plugins,
    );
    final undo = await MirrorDownloadUndo.capture([
      for (final dirs in mirrorDirs.values) ...dirs,
    ]);
    return CancelledDownloadRollback._(
      undo,
      before,
      mirrorDirs,
      otzaria: otzaria,
      library: library,
      plugins: plugins,
      defender: defender,
    );
  }

  final MirrorDownloadUndo _undo;
  final OnlineAnswersBeforeDownload _before;
  final Map<MirrorComponent, List<String>> _dirs;
  final OtzariaModuleController _otzaria;
  final LibraryModuleController _library;
  final PluginsModuleController _plugins;
  final DefenderModuleController? _defender;

  @override
  Future<void> rollback(Set<MirrorComponent> inProgress) async {
    try {
      await _undo.revert(roots: [
        for (final component in inProgress) ...?_dirs[component],
      ]);
    } finally {
      if (inProgress.contains(MirrorComponent.library)) {
        await _library.rewriteMirrorApiIndex();
      }
      await refreshAfterCancelledDownload(
        otzaria: _otzaria,
        library: _library,
        plugins: _plugins,
        defender: _defender,
        before: _before,
        reverted: inProgress,
      );
    }
  }
}
