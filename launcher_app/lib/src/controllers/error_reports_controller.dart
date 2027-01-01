import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:error_reports_manager/error_reports_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:library_manager/library_manager.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart' show OtzariaCapabilities;

import '../services/app_logger.dart';
import 'dispose_guard.dart';

typedef ReportCollectOutcome = ({int collected, String? error});

class ErrorReportsController extends ChangeNotifier
    with DisposeGuard, SilentAfterDispose {
  ErrorReportsController({
    required this.outbox,
    required Future<OtzariaReportQueue?> Function() resolveQueue,
    Future<List<String>> Function()? findUnmigratedLegacy,
    ErrorReportUploader? uploader,
  })  : _resolveQueue = resolveQueue,
        _findUnmigratedLegacy = findUnmigratedLegacy,
        _uploader = uploader ?? ErrorReportUploader();

  factory ErrorReportsController.forDrive({
    required String stateDir,
    String? dataDir,
    String? stateFilesDir,
    required Future<String?> Function() launchPath,
  }) {
    LibraryDbLocator locatorFor(String launch) => LibraryDbLocator.forLaunch(
          stateDir: stateFilesDir ?? stateDir,
          launchPath: launch,
          dataDir: dataDir ?? stateDir,
        );
    var lastSkipped = '';
    void logSkipped(SkippedReports skipped) {
      final text =
          skipped.entries.map((e) => '${e.key} (${e.value})').join(', ');
      if (text == lastSkipped) return;
      lastSkipped = text;
      if (text.isEmpty) return;
      AppLogger.maybeInstance
          ?.info('דיווחים שנשארים בתור של אוצריא ולא ייאספו: $text');
    }

    return ErrorReportsController(
      outbox: DirectoryReportOutbox(
        DirectoryReportOutbox.dirIn(stateDir),
        onInvalid: (path, e) =>
            AppLogger.maybeInstance?.warn('דיווח פגום דולג: $path ($e)'),
      ),
      resolveQueue: () async {
        final launch = await launchPath();
        if (launch == null) return null;
        return resolveOtzariaReportQueue(
          launchPath: launch,
          locator: locatorFor(launch),
          onCounted: logSkipped,
        );
      },
      findUnmigratedLegacy: () async {
        final launch = await launchPath();
        if (launch == null) return const [];
        return unmigratedLegacyReports(
          launchPath: launch,
          locator: locatorFor(launch),
        );
      },
    );
  }

  /// `user_state.db` של ההתקנה הזו, או `null` כשאין מה לגעת בו.
  static Future<OtzariaReportQueue?> resolveOtzariaReportQueue({
    required String launchPath,
    required LibraryDbLocator locator,
    void Function(SkippedReports skipped)? onCounted,
  }) async {
    final dataRoot = await locator.otzariaSettingsRoot(launchPath);
    if (dataRoot == null) return null;
    final db = await _userStateDb(dataRoot, locator);
    if (db == null) return null;
    final capabilities = await OtzariaCapabilities.read(dataRoot);
    return UserStateReportQueue(
      db,
      reportsQueueFormat: capabilities?.reportsQueueFormat,
      onCounted: onCounted,
    );
  }

  static Future<List<String>> unmigratedLegacyReports({
    required String launchPath,
    required LibraryDbLocator locator,
  }) async {
    final dataRoot = await locator.otzariaSettingsRoot(launchPath);
    if (dataRoot == null) return const [];
    return findUnmigratedReportBoxes(
      dataRoot: dataRoot,
      userStateDb: await _userStateDb(dataRoot, locator),
    );
  }

  static Future<String?> _userStateDb(
    String dataRoot,
    LibraryDbLocator locator,
  ) async {
    final settings = await locator.settingsReader.read(dataRoot);
    return locateUserStateDb(
      dataRoot: dataRoot,
      databasesPathSetting: settings?.databasesPath,
      libraryPathSetting: settings?.libraryPath,
    );
  }

  final ReportOutbox outbox;
  final Future<OtzariaReportQueue?> Function() _resolveQueue;
  final Future<List<String>> Function()? _findUnmigratedLegacy;

  List<String> unmigratedLegacy = const [];
  final ErrorReportUploader _uploader;

  int outboxCount = 0;
  bool isCollecting = false;
  bool isUploading = false;
  ReportUploadProgress? progress;
  ReportUploadCancellation? _cancellation;
  Timer? _automaticUpload;

  void startAutomaticPluginUpload() {
    _automaticUpload?.cancel();
    unawaited(uploadAutomaticPluginReports());
    _automaticUpload = Timer.periodic(const Duration(minutes: 5), (_) {
      unawaited(uploadAutomaticPluginReports());
    });
  }

  Future<String> queuePluginReport({
    required String pluginUid,
    required String pluginName,
    required String pluginVersion,
    required String reportType,
    required String details,
    String? reporterEmail,
    List<AppReportImage> images = const [],
  }) async {
    final imageBytes =
        images.fold<int>(0, (sum, image) => sum + image.bytes.length);
    if (images.length > AppReportImage.maxCount ||
        images.any((image) => image.bytes.length > AppReportImage.maxBytes) ||
        imageBytes > AppReportImage.maxTotalBytes) {
      throw ArgumentError.value(images.length, 'images', 'over the size limit');
    }
    final record = PluginReportRecord(
      reportId: AppReport.generateReportId(),
      pluginUid: pluginUid,
      pluginName: pluginName,
      pluginVersion: pluginVersion,
      reportType: reportType,
      details: details.trim(),
      reporterEmail: reporterEmail?.trim(),
      platform: Platform.operatingSystem,
      createdAt: DateTime.now(),
      images: images,
    );
    final bytes = await Isolate.run(
      () => OutboxReport.encodeFile(OutboxReport.fileJson(
        reportId: 'plugin-${record.reportId}',
        bookTitle: pluginName,
        createdAt: record.createdAt.toUtc().toIso8601String(),
        endpoint: OutboxReport.pluginReportingEndpoint,
        body: record.toApiPayload(),
        autoUpload: true,
      )),
    );
    await outbox.write('plugin-${record.reportId}', bytes);
    await refreshOutbox();
    return 'plugin-${record.reportId}';
  }

  int get batchSize => _uploader.batchSize;
  int estimateMinutes(int count) => _uploader.estimateMinutes(count);

  @override
  void dispose() {
    _automaticUpload?.cancel();
    stop();
    _uploader.close();
    super.dispose();
  }

  Future<void> refreshOutbox() async {
    try {
      outboxCount = await outbox.count();
    } catch (e) {
      AppLogger.maybeInstance?.warn('קריאת תיבת הדיווחים נכשלה: $e');
      outboxCount = 0;
    }
    notifyListeners();
  }

  Future<int> pendingToOffer() async => await countWaiting() ?? 0;

  /// `null` = הספירה אינה זמינה או שפעולת דיווחים כבר מתבצעת.
  Future<int?> countWaiting({bool otzariaRunning = false}) async {
    if (isUploading || isCollecting) return null;
    if (!otzariaRunning) {
      try {
        unmigratedLegacy = await _findUnmigratedLegacy?.call() ?? const [];
      } catch (e) {
        AppLogger.maybeInstance?.warn('בדיקת תורי Hive ישנים נכשלה: $e');
      }
      if (unmigratedLegacy.isNotEmpty) {
        AppLogger.maybeInstance?.info(
          'תורי דיווחים ישנים שלא הועברו: ${unmigratedLegacy.join(', ')}',
        );
      }
    }
    try {
      final queue = await _resolveQueue();
      if (queue == null) return 0;
      return otzariaRunning
          ? await queue.countSendableWhileOpen()
          : await queue.countSendable();
    } catch (e) {
      AppLogger.maybeInstance?.warn('קריאת תור הדיווחים של אוצריא נכשלה: $e');
      return null;
    }
  }

  Future<ReportCollectOutcome> collect() async {
    if (isCollecting || isUploading) return (collected: 0, error: null);
    isCollecting = true;
    notifyListeners();
    try {
      final queue = await _resolveQueue();
      if (queue == null) return (collected: 0, error: null);
      final result = await queue.collectTo(outbox);
      final error = result.error;
      if (error == null) return result;
      AppLogger.maybeInstance?.warn('איסוף חלקי: $error');
      return (
        collected: result.collected,
        error: AppL10n.strings.errorReportsDomain.someNotCollected,
      );
    } catch (e) {
      AppLogger.maybeInstance?.error('איסוף הדיווחים נכשל', e);
      return (
        collected: 0,
        error: AppL10n.strings.errorReportsDomain.queueUnreadable,
      );
    } finally {
      isCollecting = false;
      await refreshOutbox();
    }
  }

  Future<ReportUploadResult?> upload() => _upload();

  Future<ReportUploadResult?> uploadAutomaticPluginReports(
      {String? reportId}) async {
    if (isUploading || isCollecting || isDisposed) return null;
    try {
      final pending = await outbox.list();
      if (!pending.any((report) =>
          _isAutomaticPlugin(report) &&
          (reportId == null || report.reportId == reportId))) {
        return null;
      }
    } catch (e) {
      AppLogger.maybeInstance?.warn('קריאת תיבת דיווחי התוספים נכשלה: $e');
      return null;
    }
    return _upload(automaticOnly: true, reportId: reportId);
  }

  static bool _isAutomaticPlugin(OutboxReport report) =>
      report.autoUpload &&
      report.endpoint.toString() == OutboxReport.pluginReportingEndpoint;

  Future<ReportUploadResult?> _upload(
      {bool automaticOnly = false, String? reportId}) async {
    if (isUploading || isCollecting || isDisposed) return null;
    final cancellation = _cancellation = ReportUploadCancellation();
    isUploading = true;
    progress = null;
    notifyListeners();
    try {
      final result = await _uploader.upload(
        outbox,
        cancellation: cancellation,
        where: automaticOnly
            ? (report) =>
                _isAutomaticPlugin(report) &&
                (reportId == null || report.reportId == reportId)
            : null,
        onProgress: (p) {
          progress = p;
          notifyListeners();
        },
      );
      for (final r in result.rejections) {
        AppLogger.maybeInstance?.warn(
          'דיווח ${r.reportId} (${r.bookTitle}) נדחה: ${r.reason}',
        );
      }
      return result;
    } catch (e) {
      AppLogger.maybeInstance?.error('העלאת הדיווחים נכשלה', e);
      return ReportUploadResult(
        total: 0,
        sent: 0,
        rejected: 0,
        remaining: 0,
        error: AppL10n.strings.errorReportsDomain.outboxUnreadable('$e'),
      );
    } finally {
      isUploading = false;
      progress = null;
      _cancellation = null;
      if (!isDisposed) await refreshOutbox();
    }
  }

  /// עוצר מיד, גם באמצע ההמתנה בין מנות.
  void stop() => _cancellation?.cancel();
}
