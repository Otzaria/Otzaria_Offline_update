abstract interface class AutoInstallLibrary {
  bool get isFreshInstall;
  bool get hasUpdateAvailable;

  /// The database is current; [smartSearchOnly] — and only Otzaria can install
  /// what waits.
  bool get companionsOnly;
  bool get smartSearchOnly;

  /// The same decision as "update here": Otzaria applies the DB update itself.
  Future<bool> canHandOffToOtzaria();
  Future<void> update();
  Future<void> recheck();
}

abstract interface class AutoInstallApp {
  bool get isInstalled;
  bool get hasUpdateAvailable;
  Future<void> install({required bool useWizard});
}

class AutoInstallFlow {
  const AutoInstallFlow({
    required this.library,
    required this.app,
    required this.isOtzariaRunning,
    required this.isDownloading,
    required this.exitPending,
    required this.isActive,
  });

  final AutoInstallLibrary library;
  final AutoInstallApp app;
  final Future<bool> Function() isOtzariaRunning;
  final bool Function() isDownloading;
  final bool Function() exitPending;
  final bool Function() isActive;

  Future<bool> run({required bool enabled}) async {
    var skippedWhileRunning = false;

    if (enabled && app.isInstalled && app.hasUpdateAvailable) {
      if (await isOtzariaRunning()) {
        skippedWhileRunning = true;
      } else if (!exitPending()) {
        await app.install(useWizard: false);
        if (!isActive()) return false;
        if (!isDownloading()) await library.recheck();
        if (!isActive()) return false;
      }
    }

    if (enabled &&
        !isDownloading() &&
        !library.isFreshInstall &&
        library.hasUpdateAvailable &&
        !library.smartSearchOnly) {
      if (await isOtzariaRunning()) {
        skippedWhileRunning = true;
      } else if (!exitPending() &&
          (library.companionsOnly || !await library.canHandOffToOtzaria())) {
        // Otzaria's own update asks in its window: "update here" offers it.
        await library.update();
      }
    }

    return skippedWhileRunning;
  }
}
