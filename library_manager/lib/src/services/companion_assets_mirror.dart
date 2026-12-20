import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:path/path.dart' as p;
import 'package:seforim_library_updater/seforim_library_updater.dart';

import 'atomic_file.dart' show writeBytesAtomically, writeStringAtomically;
import 'biographies_bundle.dart';
import 'companion_assets.dart';
import 'companion_assets_installer.dart';
import 'download_connections.dart';
import 'github_fetch.dart';
import 'zstd_decompressor.dart';

/// מוריד למראה את הקבצים הנלווים ממקורות ההפצה של אוצריא.
/// כשל בהורדת פריט אחד אינו מונע עדכון של הפריטים האחרים.
class CompanionAssetsMirror {
  CompanionAssetsMirror({
    http.Client? httpClient,
    DownloadScheduler? scheduler,
    this.planReuseWindow = const Duration(minutes: 10),
    DateTime Function()? clock,
    bool Function(String)? removableProbe,
    WriteSpeedProbe? writeProbe,
  }) : _scheduler = scheduler ?? DownloadScheduler(),
       _writeProbe = writeProbe ?? driveWriteSpeed,
       _httpClient = httpClient ?? http.Client(),
       _ownsClient = httpClient == null,
       _removableProbe = removableProbe ?? isRemovableDrive,
       _clock = clock ?? DateTime.now {
    _downloader = PatchDownloader(
      httpClient: _httpClient,
      decompress: const ZstdDecompressor().call,
      maxConnections: connectionsPerFile(_scheduler),
    );
  }

  /// המאגרים שאוצריא מושכת מהם — ראו `CompanionAssetsService`,
  /// `ExternalCatalogRepository` ו-`MagicDictionaryDownloader`.
  static const String talmudReleaseApi =
      'https://api.github.com/repos/Otzaria/otzaria-library/releases/latest';
  static const String catalogReleaseApi =
      'https://api.github.com/repos/Otzaria/otzar-HB_catalog/releases/latest';
  static const String dictionaryReleaseApi =
      'https://api.github.com/repos/Otzaria/SeforimMagicIndexer/releases/latest';

  /// רשימת ה-releases של מאגרי המילון והביוגרפיות, למשיכת ההיסטוריה.
  static const int releaseHistoryLimit = 100;
  static const String dictionaryReleasesApi =
      'https://api.github.com/repos/Otzaria/SeforimMagicIndexer/releases'
      '?per_page=$releaseHistoryLimit';
  static const String biographiesReleasesApi =
      'https://api.github.com/repos/Otzaria/toldot-gedolei-yisrael/releases'
      '?per_page=$releaseHistoryLimit';

  static const String biographiesReleaseApi =
      'https://api.github.com/repos/Otzaria/toldot-gedolei-yisrael/releases/latest';
  static final _gitId = RegExp(r'^[0-9a-f]{40}$');
  static const String biographiesFileName = 'biographies-app.json.gz';
  static const String _libraryApi =
      'https://api.github.com/repos/Otzaria/otzaria-library';
  static const String biographyLinksFileName = 'author_biographies.json';
  static const String biographyLinksCommitsApi =
      '$_libraryApi/commits?sha=main&path=$biographyLinksFileName&per_page=2';

  /// סדר ההעדפה של `DatabaseConstants.lexicalReleaseAssetFileNames` באוצריא.
  static const List<String> dictionaryAssetNames = [
    'lexical-v2.db',
    dictionaryFileName,
  ];

  static const String talmudArchiveFileName = 'talmud_bavli_latest.tar.zst';
  static const String catalogArchiveFileName = 'otzar-HB_catalog.db.zst';
  static const String catalogDatabaseFileName = 'otzar-HB_catalog.db';
  static const String catalogVersionFileName = 'version.txt';
  static const String dictionaryFileName = 'lexical.db';

  final http.Client _httpClient;
  final bool _ownsClient;
  late final PatchDownloader _downloader;
  PatchDownloader? _singleDownloader;
  final bool Function(String) _removableProbe;
  final WriteSpeedProbe _writeProbe;

  @visibleForTesting
  int get maxConnectionsPerFile => _downloader.maxConnections;

  @visibleForTesting
  Future<int> maxConnectionsFor(String destPath, {String? token}) async =>
      (await _downloaderFor(destPath, token: token)).maxConnections;

  /// הפריטים אינם תלויים זה בזה, ולכן הם יורדים במקביל — התלמוד לבדו
  /// הוא ~450MB, והמילון והקטלוג היו מחכים לו בתור בלי סיבה. מוזרק מבחוץ
  /// כדי שהם יחלקו תקרת חיבורים אחת עם הורדת המסד שרצה במקביל.
  final DownloadScheduler _scheduler;

  Duration timeout = const Duration(seconds: 30);

  final Duration planReuseWindow;
  final DateTime Function() _clock;
  ({String destDir, DateTime at, Map<CompanionAsset, _CompanionPlan> plans})?
  _peekedPlans;

  Map<CompanionAsset, _CompanionPlan> _takePeekedPlans(String destDir) {
    final peeked = _peekedPlans;
    _peekedPlans = null;
    if (peeked == null || peeked.destDir != destDir) return const {};
    final age = _clock().difference(peeked.at);
    if (age.isNegative || age >= planReuseWindow) return const {};
    return peeked.plans;
  }

  set connectTimeout(Duration value) {
    _downloader.connectTimeout = value;
    _singleDownloader?.connectTimeout = value;
  }

  /// ביעד נשלף איטי לכתיבה (או שהמדידה נכשלה): חיבור יחיד כותב פעם אחת. נכס
  /// עם מצב פיצול חי משלו ([token]) ממשיך בחלוקה; של נכס אחר או יתום — לא.
  Future<PatchDownloader> _downloaderFor(
    String destPath, {
    String? token,
    bool Function()? isCancelled,
  }) async {
    final connections = await connectionsForAsset(
      _scheduler,
      destPath,
      token: token,
      removableProbe: _removableProbe,
      writeProbe: _writeProbe,
      isCancelled: isCancelled,
    );
    if (connections == _downloader.maxConnections) return _downloader;
    return _singleDownloader ??= PatchDownloader(
      httpClient: _httpClient,
      decompress: const ZstdDecompressor().call,
      maxConnections: 1,
    )..connectTimeout = _downloader.connectTimeout;
  }

  /// ממלא את [destDir] בקבצים וכותב `companions.json`. מחזיר את
  /// המניפסט שנכתב. פריט שנכשל פשוט לא ייכלל בו — ובמחשב הלא-מקוון פשוט לא
  /// יותקן, בלי להכשיל את השאר.
  Future<CompanionMirrorManifest> sync({
    required String destDir,
    void Function(String? stage)? onStage,
    void Function(int downloaded, int? total)? onBytesProgress,
    void Function(String assetName, Object error)? onWarning,
    void Function(Object error, StackTrace stack)? onStorageFailure,
    bool Function()? isCancelled,
  }) async {
    await Directory(destDir).create(recursive: true);
    final manifestPath = p.join(destDir, CompanionMirrorManifest.fileName);
    return withFileOperationLock(
      manifestPath,
      () => _syncLocked(
        destDir,
        manifestPath,
        onStage,
        onBytesProgress,
        onWarning,
        onStorageFailure,
        isCancelled,
      ),
    );
  }

  Future<CompanionMirrorManifest> _syncLocked(
    String destDir,
    String manifestPath,
    void Function(String? stage)? onStage,
    void Function(int downloaded, int? total)? onBytesProgress,
    void Function(String assetName, Object error)? onWarning,
    void Function(Object error, StackTrace stack)? onStorageFailure,
    bool Function()? isCancelled,
  ) async {
    final strings = AppL10n.strings.libraryDomain;
    final previous = await CompanionMirrorManifest.load(destDir);
    final reusable = _takePeekedPlans(destDir);
    final entries = <CompanionAsset, CompanionMirrorEntry>{};
    (StorageFullException, StackTrace)? storageFailure;
    (StorageCorruptException, StackTrace)? corruptFailure;
    final activeStages = <CompanionAsset, String>{};
    void reportStage(CompanionAsset asset, String? stage) {
      if (stage == null) {
        activeStages.remove(asset);
      } else {
        activeStages[asset] = stage;
      }
      onStage?.call(
        activeStages.isEmpty ? null : activeStages.values.join('\n'),
      );
    }

    // A complete file already on the drive stays listed when its refresh fails
    // or never starts.
    Future<void> keepPrevious(CompanionAsset asset) async {
      final kept = previous?.entries[asset];
      if (kept != null &&
          kept.fileName.isNotEmpty &&
          await _isCompleteFile(p.join(destDir, kept.fileName), kept.size)) {
        entries[asset] = kept;
      }
    }

    Future<void> run(
      CompanionAsset asset,
      String name,
      Future<void> Function() body,
    ) async {
      _throwIfCancelled(isCancelled);
      if (storageFailure != null || corruptFailure != null) {
        await keepPrevious(asset);
        return;
      }
      try {
        await body();
      } catch (error, stack) {
        if (_isCancellation(error)) rethrow;
        final full = storageFullFromUpstream(error);
        if (full != null) {
          if (storageFailure == null) {
            storageFailure = (full, stack);
            onStorageFailure?.call(full, stack);
          }
        } else if (storageCorruptFromUpstream(error) case final damaged?) {
          if (corruptFailure == null) {
            corruptFailure = (damaged, stack);
            onStorageFailure?.call(damaged, stack);
          }
        } else {
          onWarning?.call(name, error);
        }
        await keepPrevious(asset);
      } finally {
        reportStage(asset, null);
      }
    }

    // **הגילוי קודם להורדה, ובכוונה.** היעד של מד הבייטים חייב להיות ידוע
    // לפני הבייט הראשון; כשהוא התברר רק אחרי ששלושת הפריטים כבר ירדו, המד
    // נמדד עד אז בסרגל אחר לגמרי וקפץ ברגע המעבר. אלה שאילתות API בלבד,
    // ולכן הן אינן נכנסות לתקרת ההורדות.
    final plans = <CompanionAsset, _CompanionPlan>{};
    Future<void> plan(
      CompanionAsset asset,
      String name,
      Future<_CompanionPlan> Function() body,
    ) => run(asset, name, () async {
      reportStage(asset, strings.companionChecking(name));
      plans[asset] = reusable[asset] ?? await body();
    });

    await Future.wait<void>([
      plan(
        CompanionAsset.talmud,
        strings.companionTalmudName,
        () => _planTalmud(destDir),
      ),
      plan(
        CompanionAsset.catalog,
        strings.companionCatalogName,
        () => _planCatalog(destDir),
      ),
      plan(
        CompanionAsset.dictionary,
        strings.companionDictionaryName,
        () => _planDictionary(destDir),
      ),
      plan(
        CompanionAsset.biographies,
        strings.companionBiographiesName,
        () => _planBiographies(destDir),
      ),
      plan(
        CompanionAsset.biographyLinks,
        strings.companionBiographyLinksName,
        () => _planBiographyLinks(destDir),
      ),
    ]);

    // מונה בייטים משותף: כל פריט מדווח למשבצת משלו, והמד מתאר את
    // הסכום. בלי זה שלוש הורדות מקבילות היו דורסות זו את דיווחי זו.
    final bytes = ByteProgressAggregator(
      totalBytes: plans.values.fold<int>(
        0,
        (sum, plan) => sum + (plan.size > 0 ? plan.size : 0),
      ),
      onProgress: onBytesProgress,
    );
    // התלמוד (~450MB) ראשון: הוא הארוך מכולם, ובתקרה נמוכה מוטב שיתחיל מיד.
    // הניכוי של קובץ שכבר יושב שלם על הכונן נעשה כאן ולא כשיגיע תורו בתור —
    // יעד שיורד באמצע הוא בדיוק מה שהקפיץ את האחוזים.
    final slots = <CompanionAsset, ByteProgressSlot>{};
    for (final asset in CompanionAsset.values) {
      final plan = plans[asset];
      if (plan == null) continue;
      final complete =
          plan.size > 0 &&
          await _isCompleteFile(plan.destPath, plan.size, atLeast: true);
      slots[asset] = bytes.slot(existingBytes: complete ? plan.size : 0);
    }
    bytes.announce();

    // במקביל, לא בטור: התלמוד (~450MB) לבדו ארוך פי כמה מהשניים האחרים.
    // הביטול הוא מה שכן עוצר את כולם — `run` מפיץ אותו הלאה בלבד.
    await _scheduler.run<void>([
      for (final entry in slots.entries)
        () {
          final plan = plans[entry.key]!;
          return run(entry.key, plan.name, () async {
            final downloading = strings.companionDownloading(plan.name);
            reportStage(entry.key, downloading);
            if (plan.gitBlob != null) {
              entries[entry.key] = await _fetchBiographyLinks(
                plan,
                previous?.entries[entry.key],
                isCancelled,
              );
              entry.value.report(plan.size, plan.size);
              return;
            }
            var localStage = '';
            await _download(
              url: plan.url,
              destPath: plan.destPath,
              size: plan.size,
              sha256: plan.sha256,
              identity: plan.identity,
              progress: entry.value,
              // Reading the file back or joining its ranges is a stage, not
              // network bytes.
              onVerify: (done, total) {
                final percent = (total > 0 ? done * 100 ~/ total : 0).clamp(
                  0,
                  100,
                );
                final text = strings.companionVerifying(plan.name, percent);
                if (text == localStage) return;
                reportStage(entry.key, localStage = text);
              },
              onAssemble: (done, total) {
                final percent = (total > 0 ? done * 100 ~/ total : 0).clamp(
                  0,
                  100,
                );
                final text = strings.companionAssembling(plan.name, percent);
                if (text == localStage) return;
                reportStage(entry.key, localStage = text);
              },
              // The engine verifies a prefix before resuming: arriving bytes
              // end the stage.
              onBytes: () {
                if (localStage.isEmpty) return;
                localStage = '';
                reportStage(entry.key, downloading);
              },
              isCancelled: isCancelled,
            );
            if (localStage.isNotEmpty) reportStage(entry.key, downloading);
            if (entry.key == CompanionAsset.biographies) {
              await validateBiographiesBundle(plan.destPath, plan.entry.tag!);
            }
            entries[entry.key] = await _withHistory(
              entry.key,
              plan.entry,
              previous?.entries[entry.key],
            );
          });
        },
    ]);

    final manifest = CompanionMirrorManifest(entries: entries);
    await writeStringAtomically(
      manifestPath,
      const JsonEncoder.withIndent('  ').convert(manifest.toJson()),
    );
    final failure = storageFailure;
    if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
    final damaged = corruptFailure;
    if (damaged != null) Error.throwWithStackTrace(damaged.$1, damaged.$2);
    // Preserve active generations and partial downloads until the manifest is durable.
    final keep = {
      for (final entry in entries.values) entry.fileName,
      for (final plan in plans.values) p.basename(plan.destPath),
    };
    try {
      await for (final file in Directory(destDir).list(followLinks: false)) {
        if (file is! File) continue;
        final match = _biographyMirrorFile.firstMatch(p.basename(file.path));
        if (match == null || keep.contains(match[1])) continue;
        final asset = match[1]!.startsWith('author-')
            ? CompanionAsset.biographyLinks
            : CompanionAsset.biographies;
        final planned = plans[asset]?.entry.fileName;
        if (planned != null && entries[asset]?.fileName == planned) {
          await file.delete();
        }
      }
    } on FileSystemException catch (error) {
      onWarning?.call(strings.companionBiographiesName, error);
    }
    return manifest;
  }

  // The downloader's permanent .lock files must never be unlinked.
  static final _biographyMirrorFile = RegExp(
    r'^(biographies-[0-9a-f]{64}\.json\.gz|author-biographies-[0-9a-f]{40}\.json)'
    r'(?:\.new)?(?:\.resume|\.segments(?:\.tmp)?|\.seg-\d+)?$',
  );

  /// כמה יורד בפועל לפי [peekPending] האחרון; null כשגודל אחד הפריטים לא ידוע.
  int? get peekedPendingBytes => _peekedPendingBytes;
  int? _peekedPendingBytes;

  Future<Set<CompanionAsset>> peekPending({required String destDir}) async {
    _peekedPendingBytes = null;
    final previous = await CompanionMirrorManifest.load(destDir);
    final pending = <CompanionAsset>{};
    int? pendingBytes = 0;
    final plans = <CompanionAsset, _CompanionPlan>{};
    final errors = <Object>[];

    Future<void> check(
      CompanionAsset asset,
      Future<_CompanionPlan> Function() plan,
    ) async {
      try {
        final planned = await plan();
        plans[asset] = planned;
        final held = await _mirrorHolds(
          destDir,
          asset,
          previous?.entries[asset],
          planned.entry,
        );
        if (!held) {
          pending.add(asset);
          pendingBytes = planned.size > 0 && pendingBytes != null
              ? pendingBytes! + planned.size
              : null;
        }
      } catch (error) {
        errors.add(error);
        if (error is! StateError) {
          pending.add(asset);
          pendingBytes = null;
        }
      }
    }

    await Future.wait<void>([
      check(CompanionAsset.talmud, () => _planTalmud(destDir)),
      check(CompanionAsset.catalog, () => _planCatalog(destDir)),
      check(CompanionAsset.dictionary, () => _planDictionary(destDir)),
      check(CompanionAsset.biographies, () => _planBiographies(destDir)),
      check(CompanionAsset.biographyLinks, () => _planBiographyLinks(destDir)),
    ]);
    _peekedPlans = (destDir: destDir, at: _clock(), plans: plans);
    _peekedPendingBytes = pendingBytes;
    if (errors.length == CompanionAsset.values.length) throw errors.first;
    return pending;
  }

  /// הרשומה שבמראה היא בדיוק מה שהרשת מציעה, והקובץ שלה שלם על הכונן.
  Future<bool> _mirrorHolds(
    String destDir,
    CompanionAsset asset,
    CompanionMirrorEntry? mirrored,
    CompanionMirrorEntry planned,
  ) async {
    if (mirrored == null || mirrored.fileName != planned.fileName) return false;
    if (asset == CompanionAsset.biographyLinks) {
      return mirrored.tag == planned.tag &&
          mirrored.sha256 != null &&
          await _isCompleteFile(
            p.join(destDir, mirrored.fileName),
            planned.size,
          );
    }
    if (CompanionAssetsInstaller.mirrorMarkerOf(asset, mirrored) !=
        CompanionAssetsInstaller.mirrorMarkerOf(asset, planned)) {
      return false;
    }
    return _isCompleteFile(p.join(destDir, mirrored.fileName), mirrored.size);
  }

  Future<_CompanionPlan> _planTalmud(String destDir) async {
    final strings = AppL10n.strings.libraryDomain;
    final release = await _findTalmudRelease();
    return _CompanionPlan(
      name: strings.companionTalmudName,
      url: release.downloadUrl,
      destPath: p.join(destDir, talmudArchiveFileName),
      size: release.size,
      sha256: release.sha256,
      identity: release.identity,
      entry: CompanionMirrorEntry(
        fileName: talmudArchiveFileName,
        size: release.size,
        tag: release.tag,
        sha256: release.sha256,
        compressed: true,
      ),
    );
  }

  Future<_CompanionPlan> _planCatalog(String destDir) async {
    final strings = AppL10n.strings.libraryDomain;
    final json = await _getJson(catalogReleaseApi);
    final assets = _assetsOf(json);

    // מעדיפים את הארכיון הדחוס, ונופלים ל-DB הלא-דחוס — בדיוק כמו
    // `ExternalCatalogRepository.parseLatestDatabaseAsset`.
    final compressed = assets[catalogArchiveFileName];
    final plain = assets[catalogDatabaseFileName];
    final chosen = compressed ?? plain;
    if (chosen == null) {
      throw StateError(
        strings.companionAssetMissingInRelease(strings.companionCatalogName),
      );
    }

    final versionAsset = assets[catalogVersionFileName];
    if (versionAsset == null) {
      throw StateError(
        strings.companionAssetMissingInRelease(strings.companionCatalogName),
      );
    }
    final version = _parseVersionText(await _getText(versionAsset.downloadUrl));
    if (version == null) {
      throw StateError(
        strings.companionAssetMissingInRelease(strings.companionCatalogName),
      );
    }

    return _CompanionPlan(
      name: strings.companionCatalogName,
      url: chosen.downloadUrl,
      destPath: p.join(destDir, chosen.name),
      size: chosen.size,
      sha256: chosen.sha256,
      identity: chosen.identity,
      entry: CompanionMirrorEntry(
        fileName: chosen.name,
        size: chosen.size,
        sha256: chosen.sha256,
        version: version,
        compressed: chosen.name == catalogArchiveFileName,
      ),
    );
  }

  Future<_CompanionPlan> _planDictionary(String destDir) async {
    final strings = AppL10n.strings.libraryDomain;
    final json = await _getJson(dictionaryReleaseApi);
    final tag = (json['tag_name'] as String?)?.trim();
    // סדר ההעדפה של `DatabaseConstants.lexicalReleaseAssetFileNames` באוצריא.
    final assets = _assetList(json);
    final asset = dictionaryAssetNames
        .map(
          (name) =>
              assets.where((a) => a.downloadUrl.endsWith('/$name')).firstOrNull,
        )
        .whereType<_GithubAssetRef>()
        .firstOrNull;
    if (tag == null || tag.isEmpty || asset == null) {
      throw StateError(
        strings.companionAssetMissingInRelease(strings.companionDictionaryName),
      );
    }

    return _CompanionPlan(
      name: strings.companionDictionaryName,
      url: asset.downloadUrl,
      destPath: p.join(destDir, dictionaryFileName),
      size: asset.size,
      sha256: asset.sha256,
      identity: asset.identity,
      entry: CompanionMirrorEntry(
        fileName: dictionaryFileName,
        size: asset.size,
        tag: tag,
        sha256: asset.sha256,
        assetName: asset.name,
        publishedAt: _publishedAt(json),
      ),
    );
  }

  Future<_CompanionPlan> _planBiographies(String destDir) async {
    final strings = AppL10n.strings.libraryDomain;
    final release = await _getJson(biographiesReleaseApi);
    final tag = (release['tag_name'] as String?)?.trim();
    final asset = _assetsOf(release)[biographiesFileName];
    final digest = asset?.sha256;
    if (tag == null ||
        tag.isEmpty ||
        asset == null ||
        asset.size <= 0 ||
        digest == null ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      throw StateError(
        strings.companionAssetMissingInRelease(
          strings.companionBiographiesName,
        ),
      );
    }
    // Keep the preceding verified bundle usable until the manifest is committed.
    final name = 'biographies-$digest.json.gz';
    return _CompanionPlan(
      name: strings.companionBiographiesName,
      url: asset.downloadUrl,
      destPath: p.join(destDir, name),
      size: asset.size,
      sha256: digest,
      identity: asset.withTag(tag).identity,
      entry: CompanionMirrorEntry(
        fileName: name,
        size: asset.size,
        tag: tag,
        sha256: digest,
        publishedAt: _publishedAt(release),
      ),
    );
  }

  Future<({String blob, int size})?> _linksTreeEntry(String tree) async {
    if (!_gitId.hasMatch(tree)) return null;
    final snapshot = await _getJson('$_libraryApi/git/trees/$tree');
    if (snapshot['tree'] case final List files) {
      for (final file in files) {
        if (file case {
          'path': biographyLinksFileName,
          'type': 'blob',
          'sha': final String blob,
          'size': final int size,
        } when _gitId.hasMatch(blob) && size > 0 && size <= (8 << 20)) {
          return (blob: blob, size: size);
        }
      }
    }
    return null;
  }

  Future<_CompanionPlan> _planBiographyLinks(String destDir) async {
    final strings = AppL10n.strings.libraryDomain;
    final missing = StateError(
      strings.companionAssetMissingInRelease(
        strings.companionBiographyLinksName,
      ),
    );
    final commits = await _getJsonList(biographyLinksCommitsApi);
    if (commits.firstOrNull case {
      'sha': final String revision,
      'commit': {
        'tree': {'sha': final String tree},
        'committer': {'date': final String date},
      },
    }) {
      final updated = DateTime.tryParse(date);
      if (!_gitId.hasMatch(revision) || updated == null) throw missing;
      final entry = await _linksTreeEntry(tree);
      if (entry == null) throw missing;
      final previousTree = switch (commits) {
        [_, {'commit': {'tree': {'sha': final String prior}}}, ...] => prior,
        _ => null,
      };
      final name = 'author-biographies-${entry.blob}.json';
      return _CompanionPlan(
        name: strings.companionBiographyLinksName,
        url:
            'https://raw.githubusercontent.com/Otzaria/otzaria-library/$revision/$biographyLinksFileName',
        destPath: p.join(destDir, name),
        size: entry.size,
        sha256: null,
        identity: entry.blob,
        gitBlob: entry.blob,
        previousTree: previousTree,
        entry: CompanionMirrorEntry(
          fileName: name,
          size: entry.size,
          tag: revision,
          version: updated.millisecondsSinceEpoch ~/ 1000,
        ),
      );
    }
    throw missing;
  }

  Future<CompanionMirrorEntry> _fetchBiographyLinks(
    _CompanionPlan plan,
    CompanionMirrorEntry? previous,
    bool Function()? isCancelled,
  ) async {
    _throwIfCancelled(isCancelled);
    bool matchesBlob(List<int> bytes) =>
        bytes.length == plan.size &&
        crypto.sha1.convert([
              ...ascii.encode('blob ${bytes.length}\x00'),
              ...bytes,
            ]).toString() ==
            plan.gitBlob;
    final file = File(plan.destPath);
    List<int> bytes = await _isCompleteFile(plan.destPath, plan.size)
        ? await file.readAsBytes()
        : const [];
    if (!matchesBlob(bytes)) {
      // Raw GitHub can gzip this small JSON in transit. Its Content-Length then
      // measures transfer bytes, while the Git tree describes the decoded blob.
      final response = await githubGet(
        _httpClient,
        Uri.parse(plan.url),
        timeout: timeout,
        headers: githubUserAgentHeaders,
      );
      final strings = AppL10n.strings.libraryDomain;
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(strings.releasesRequestFailed(response.statusCode));
      }
      bytes = response.bodyBytes;
      if (!matchesBlob(bytes)) {
        throw FormatException(
          strings.companionExtractionFailed(
            strings.companionBiographyLinksName,
          ),
        );
      }
      _throwIfCancelled(isCancelled);
      await writeBytesAtomically(plan.destPath, bytes);
    }
    await validateBiographyLinks(plan.destPath);
    final entry = plan.entry;
    var previousBlob = previous?.tag == entry.tag
        ? previous?.previousBlobSha1
        : null;
    if (previousBlob == null && plan.previousTree != null) {
      // One optional tree lookup identifies the preceding unmarked app cache.
      // Offline installation can still compare known versions without it.
      try {
        previousBlob = (await _linksTreeEntry(plan.previousTree!))?.blob;
      } on Exception {
        previousBlob = null;
      }
    }
    _throwIfCancelled(isCancelled);
    return CompanionMirrorEntry(
      fileName: entry.fileName,
      size: entry.size,
      tag: entry.tag,
      version: entry.version,
      sha256: crypto.sha256.convert(bytes).toString(),
      previousBlobSha1: previousBlob,
    );
  }

  Future<void> _download({
    required String url,
    required String destPath,
    required int size,
    required String? sha256,
    required String identity,
    required ByteProgressSlot progress,
    void Function(int done, int total)? onVerify,
    void Function(int done, int total)? onAssemble,
    void Function()? onBytes,
    bool Function()? isCancelled,
  }) async {
    final verifier = _downloader;
    var target = destPath;
    if (File(destPath).existsSync() &&
        verifier.storedResumeToken(destPath) != identity) {
      final sameContent =
          sha256 != null &&
          size > 0 &&
          await verifier.verifyExistingFile(
            destPath: destPath,
            expectedSize: size,
            expectedSha256: sha256,
            resumeToken: identity,
            onVerifyProgress: onVerify,
            isCancelled: isCancelled,
          );
      if (!sameContent) target = '$destPath.new';
    }
    final dl = await _downloaderFor(
      target,
      token: identity,
      isCancelled: isCancelled,
    );
    if (isCancelled?.call() ?? false) throw const PatchDownloadCancelled();
    await dl.downloadToFile(
      url: url,
      destPath: target,
      expectedSize: size > 0 ? size : null,
      expectedSha256: sha256,
      resumeToken: identity,
      onProgress: (done, total) {
        onBytes?.call();
        progress.report(done, total);
      },
      onExistingBytes: progress.markExisting,
      onVerifyProgress: onVerify,
      onAssembleProgress: onAssemble,
      isCancelled: isCancelled,
    );
    if (target != destPath) {
      await File(target).rename(destPath);
      final stagedSidecar = File(PatchDownloader.resumeSidecarPath(target));
      if (stagedSidecar.existsSync()) {
        await stagedSidecar.rename(PatchDownloader.resumeSidecarPath(destPath));
      }
    }
  }

  /// ה-release העדכני שמכיל את נכס התלמוד: קודם `releases/latest`, ואם הנכס
  /// חסר בו — סריקה של עד שלושה עמודים, כמו
  /// `CompanionAssetsService.findLatestTalmudRelease`.
  Future<_GithubAssetRef> _findTalmudRelease() async {
    final latest = await _getJson(talmudReleaseApi);
    final fromLatest = _talmudAssetOf(latest);
    if (fromLatest != null) return fromLatest;

    for (var page = 1; page <= 3; page++) {
      final list = await _getJsonList(
        talmudReleaseApi.replaceFirst(
          '/releases/latest',
          '/releases?per_page=100&page=$page',
        ),
      );
      if (list.isEmpty) break;
      for (final release in list) {
        if (release['prerelease'] == true) continue;
        final asset = _talmudAssetOf(release);
        if (asset != null) return asset;
      }
    }
    throw StateError(
      AppL10n.strings.libraryDomain.companionAssetMissingInRelease(
        AppL10n.strings.libraryDomain.companionTalmudName,
      ),
    );
  }

  /// הקובץ קיים ובאורך שהרשומה מבטיחה. גודל 0 ברשומה (מקור שלא הצהיר על
  /// גודל) נבדק כ"לא ריק" בלבד — אין מול מה להשוות.
  /// [atLeast] מרפה את ההשוואה ל"לפחות", כדי שתתאים בדיוק לתנאי שבו
  /// [PatchDownloader] מדלג על ההורדה — זה מה שמותר לנכות מראש מהיעד.
  Future<bool> _isCompleteFile(
    String path,
    int expectedSize, {
    bool atLeast = false,
  }) async {
    final file = File(path);
    if (!await file.exists()) return false;
    final length = await file.length();
    if (expectedSize <= 0) return length > 0;
    return atLeast ? length >= expectedSize : length == expectedSize;
  }

  _GithubAssetRef? _talmudAssetOf(Map<String, dynamic> release) {
    final tag = (release['tag_name'] as String?)?.trim();
    if (tag == null || tag.isEmpty) return null;
    final asset = _assetsOf(release)[talmudArchiveFileName];
    return asset?.withTag(tag);
  }

  Future<String> _getText(String url) async {
    final response = await githubGet(
      _httpClient,
      Uri.parse(url),
      timeout: timeout,
      headers: githubUserAgentHeaders,
    );
    if (response.statusCode != 200) {
      throw Exception(
        AppL10n.strings.libraryDomain.releasesRequestFailed(
          response.statusCode,
        ),
      );
    }
    return utf8.decode(response.bodyBytes);
  }

  Future<Object?> _getApiJson(String url) async {
    final response = await githubGet(
      _httpClient,
      Uri.parse(url),
      timeout: timeout,
    );
    if (response.statusCode != 200) {
      throw Exception(
        AppL10n.strings.libraryDomain.releasesRequestFailed(
          response.statusCode,
        ),
      );
    }
    return decodeGithubJson(response);
  }

  Future<Map<String, dynamic>> _getJson(String url) async {
    final decoded = await _getApiJson(url);
    if (decoded is! Map<String, dynamic>) {
      throw FormatException(
        AppL10n.strings.libraryDomain.releasesResponseNotList,
      );
    }
    return decoded;
  }

  /// תג שלא השתנה שומר את ההיסטוריה שבכונן בלי בקשת API (המכסה קטנה); כשל
  /// משיכה משאיר אותה בלי אזהרה, כי היא מידע לאוצריא בלבד.
  Future<CompanionMirrorEntry> _withHistory(
    CompanionAsset item,
    CompanionMirrorEntry entry,
    CompanionMirrorEntry? previous,
  ) async {
    final api = switch (item) {
      CompanionAsset.dictionary => dictionaryReleasesApi,
      CompanionAsset.biographies => biographiesReleasesApi,
      _ => null,
    };
    if (api == null) return entry;
    var history = previous?.history ?? const <CompanionReleaseRecord>[];
    var checked = previous?.tag == entry.tag && previous!.historyChecked;
    if (!checked) {
      try {
        final fetched = _historyOf(await _getJsonList(api));
        if (fetched.isNotEmpty) {
          history = fetched;
          checked = true;
        }
      } catch (error) {
        if (_isCancellation(error)) rethrow;
      }
    }
    // What the drive held until now stays known even when the list failed.
    for (final held in [entry, ?previous]) {
      if (held.tag != null &&
          held.tag!.isNotEmpty &&
          !history.any((r) => r.tag == held.tag)) {
        history = [
          ...held == entry
              ? [_recordOf(held)]
              : const <CompanionReleaseRecord>[],
          ...history,
          if (held != entry) _recordOf(held),
        ];
      }
    }
    return entry.withHistory(history, checked: checked);
  }

  static CompanionReleaseRecord _recordOf(CompanionMirrorEntry entry) =>
      CompanionReleaseRecord(
        tag: entry.tag!,
        prerelease: false,
        publishedAt: entry.publishedAt,
        assets: [
          CompanionReleaseAsset(
            name: entry.assetName ?? entry.fileName,
            size: entry.size,
            sha256: entry.sha256,
          ),
        ],
      );

  static final RegExp _digestPattern = RegExp(r'^sha256:([0-9a-fA-F]{64})$');

  static List<CompanionReleaseRecord> _historyOf(
    List<Map<String, dynamic>> releases,
  ) {
    final records = <CompanionReleaseRecord>[];
    final seen = <String>{};
    for (final release in releases) {
      final tag = (release['tag_name'] as String?)?.trim();
      // A draft is not published: Otzaria would read it as a real release.
      if (tag == null || tag.isEmpty || release['draft'] == true) continue;
      if (!seen.add(tag)) continue;
      final assets = release['assets'];
      records.add(
        CompanionReleaseRecord(
          tag: tag,
          prerelease: release['prerelease'] == true,
          publishedAt: _publishedAt(release),
          assets: [
            if (assets is List)
              for (final a in assets.whereType<Map<String, dynamic>>())
                if (a['name'] is String && (a['name'] as String).isNotEmpty)
                  CompanionReleaseAsset(
                    name: a['name'] as String,
                    size: (a['size'] as num?)?.toInt() ?? 0,
                    sha256: switch (a['digest']) {
                      final String d when _digestPattern.hasMatch(d) =>
                        d.substring('sha256:'.length).toLowerCase(),
                      _ => null,
                    },
                  ),
          ],
        ),
      );
    }
    return records;
  }

  static String? _publishedAt(Map<String, dynamic> release) =>
      switch (release['published_at']) {
        final String at when DateTime.tryParse(at) != null => at,
        _ => null,
      };

  Future<List<Map<String, dynamic>>> _getJsonList(String url) async {
    final decoded = await _getApiJson(url);
    if (decoded is! List) return const [];
    return decoded.whereType<Map<String, dynamic>>().toList(growable: false);
  }

  Map<String, _GithubAssetRef> _assetsOf(Map<String, dynamic> release) => {
    for (final asset in _assetList(release)) asset.name: asset,
  };

  List<_GithubAssetRef> _assetList(Map<String, dynamic> release) {
    final raw = release['assets'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map<String, dynamic>>()
        .map((json) {
          final digest = json['digest'] as String?;
          return _GithubAssetRef(
            name: (json['name'] as String?) ?? '',
            downloadUrl: (json['browser_download_url'] as String?) ?? '',
            size: (json['size'] as num?)?.toInt() ?? 0,
            sha256: digest != null && digest.startsWith('sha256:')
                ? digest.substring('sha256:'.length)
                : null,
            id: json['id']?.toString() ?? '',
            updatedAt: json['updated_at']?.toString() ?? '',
          );
        })
        .where((a) => a.downloadUrl.isNotEmpty)
        .toList(growable: false);
  }

  static int? _parseVersionText(String raw) => int.tryParse(raw.trim());

  bool _isCancellation(Object error) => error is PatchDownloadCancelled;

  void _throwIfCancelled(bool Function()? isCancelled) {
    if (isCancelled?.call() ?? false) throw const PatchDownloadCancelled();
  }

  void dispose() {
    unawaited(settleWriteProbes(cancel: true));
    _downloader.dispose();
    _singleDownloader?.dispose();
    if (_ownsClient) _httpClient.close();
  }
}

/// כל מה שנדרש להורדת פריט נלווה אחד, אחרי שהגילוי הסתיים ולפני שבייט
/// כלשהו עבר. [size] כאן הוא מה שמאפשר להכריז על יעד ההורדה מראש.
class _CompanionPlan {
  const _CompanionPlan({
    required this.name,
    required this.url,
    required this.destPath,
    required this.size,
    required this.sha256,
    required this.identity,
    required this.entry,
    this.gitBlob,
    this.previousTree,
  });

  final String name;
  final String url;
  final String destPath;
  final int size;
  final String? sha256;
  final String identity;

  /// הרשומה שתיכתב ל-`companions.json` אם ההורדה תצליח.
  final CompanionMirrorEntry entry;
  final String? gitBlob;
  final String? previousTree;
}

/// נכס בודד מתוך JSON של release, בצורה שנוחה להורדה מאומתת.
class _GithubAssetRef {
  const _GithubAssetRef({
    required this.name,
    required this.downloadUrl,
    required this.size,
    required this.id,
    required this.updatedAt,
    this.sha256,
    this.tag,
  });

  final String name;
  final String downloadUrl;
  final int size;
  final String? sha256;
  final String id;
  final String updatedAt;
  final String? tag;

  /// זהות שקושרת קובץ חלקי ל-release מסוים — העלאה-מחדש תחת אותו תג משנה
  /// את ה-id/updated_at, כך ששריד ישן לא ייחשב עדכני.
  String get identity => '$tag|$size|$id|$updatedAt';

  _GithubAssetRef withTag(String value) => _GithubAssetRef(
    name: name,
    downloadUrl: downloadUrl,
    size: size,
    id: id,
    updatedAt: updatedAt,
    sha256: sha256,
    tag: value,
  );
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
