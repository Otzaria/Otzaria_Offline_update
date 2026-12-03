import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// מחלץ את ה-id האמיתי של התוסף מתוך `manifest.json` שבקובץ ה-`.otzplugin`.
///
/// **למה זה קריטי:** ה-`id` שה-API הציבורי מחזיר הוא מזהה מסד-הנתונים של
/// האתר, ואילו אוצריא מתקינה תחת `installed/<manifest.id>/`. השוואה לפי
/// ה-id של הקטלוג לעולם לא תזהה תוסף מותקן.
abstract final class PluginManifestReader {
  static const _manifestEntryName = 'manifest.json';
  static const maxManifestBytes = 1024 * 1024;

  /// מחזיר את ה-id, או `null` אם הקובץ אינו ZIP תקין / חסר manifest / ה-id
  /// ריק. **לא זורק** — תוסף בודד עם קובץ פגום פשוט לא ישווה למותקן, וזה
  /// עדיף על הפלת הסנכרון כולו.
  static String? readId(String pluginFilePath) {
    return idOf(read(pluginFilePath));
  }

  static String? idOf(Map<String, dynamic>? manifest) {
    final id = manifest?['id'];
    return id is String && id.trim().isNotEmpty ? id.trim() : null;
  }

  static Map<String, dynamic>? read(String pluginFilePath) =>
      readDetailed(pluginFilePath).manifest;

  /// \u05DB\u05DE\u05D5 [read], \u05D0\u05D1\u05DC \u05DE\u05D7\u05D6\u05D9\u05E8 \u05D2\u05DD \u05D0\u05EA \u05E1\u05D9\u05D1\u05EA \u05D4\u05DB\u05E9\u05DC, \u05DB\u05D3\u05D9 \u05E9\u05D4\u05D9\u05D5\u05DE\u05DF \u05D9\u05D1\u05D3\u05D9\u05DC \u05E7\u05D5\u05D1\u05E5 \u05E9\u05D0\u05D9\u05E0\u05D5 ZIP
  /// \u05DE\u05E9\u05D2\u05D9\u05D0\u05EA \u05E7\u05E8\u05D9\u05D0\u05D4 \u05DE\u05D4\u05D3\u05D9\u05E1\u05E7.
  static ManifestRead readDetailed(String pluginFilePath) {
    InputFileStream? input;
    try {
      input = InputFileStream(pluginFilePath);
      final archive = ZipDecoder().decodeStream(input, verify: false);
      if (archive.files.isEmpty) {
        return const ManifestRead.failed('notZip:empty');
      }
      final entry = archive.files.where(
        (f) => f.isFile && f.name == _manifestEntryName,
      );
      if (entry.isEmpty) return const ManifestRead.failed('noManifest');

      if (entry.first.size > maxManifestBytes) {
        return const ManifestRead.failed('manifestTooLarge');
      }

      final bytes = boundedBytes(entry.first, maxManifestBytes);
      if (bytes == null) return const ManifestRead.failed('manifestTooLarge');
      final text =
          utf8.decode(bytes, allowMalformed: true).replaceFirst('\uFEFF', '');
      final Object? decoded;
      try {
        decoded = jsonDecode(text);
      } on FormatException {
        return const ManifestRead.failed('badJson');
      }
      return decoded is Map
          ? ManifestRead(Map<String, dynamic>.from(decoded), null)
          : const ManifestRead.failed('manifestNotObject');
    } on io.FileSystemException catch (e) {
      return ManifestRead.failed('io:${e.osError?.errorCode ?? 'unknown'}');
    } catch (e) {
      return ManifestRead.failed('notZip:${e.runtimeType}');
    } finally {
      input?.closeSync();
    }
  }

  /// \u05E2\u05D3 \u05E9\u05DC\u05D5\u05E9\u05D4 \u05E0\u05D9\u05E1\u05D9\u05D5\u05E0\u05D5\u05EA: \u05E0\u05E2\u05D9\u05DC\u05D4 \u05E8\u05D2\u05E2\u05D9\u05EA \u05E9\u05DC \u05D0\u05E0\u05D8\u05D9-\u05D5\u05D9\u05E8\u05D5\u05E1 \u05D0\u05D5 \u05E9\u05DC \u05DB\u05D5\u05E0\u05DF \u05E0\u05D9\u05D9\u05D3 \u05E0\u05E8\u05D0\u05D9\u05EA
  /// \u05DB\u05E7\u05D5\u05D1\u05E5 \u05E9\u05D0\u05D9\u05E0\u05D5 \u05EA\u05D5\u05E1\u05E3, \u05D5\u05D1\u05D3\u05E8\u05DA \u05DB\u05DC\u05DC \u05D7\u05D5\u05DC\u05E4\u05EA \u05EA\u05D5\u05DA \u05E9\u05D1\u05E8\u05D9\u05E8\u05D9 \u05E9\u05E0\u05D9\u05D9\u05D4.
  static Future<ManifestRead> readWithRetry(
    String path, {
    int attempts = 3,
    Duration delay = const Duration(milliseconds: 400),
    void Function()? checkCancelled,
  }) async {
    var result = readDetailed(path);
    for (var i = 1; i < attempts && _worthRetry(result); i++) {
      checkCancelled?.call();
      await Future<void>.delayed(delay);
      checkCancelled?.call();
      result = readDetailed(path);
    }
    return result;
  }

  static bool _worthRetry(ManifestRead read) {
    final failure = read.failure;
    return read.manifest == null &&
        failure != null &&
        (failure.startsWith('io:') ||
            (failure.startsWith('notZip') && failure != 'notZip:empty'));
  }

  /// \u05E9\u05D5\u05E8\u05EA \u05D0\u05D1\u05D7\u05D5\u05DF \u05E2\u05DC \u05E7\u05D5\u05D1\u05E5 \u05E9\u05E0\u05D3\u05D7\u05D4: \u05E1\u05D9\u05D1\u05D4, \u05D2\u05D5\u05D3\u05DC \u05D5\u05E9\u05DE\u05D5\u05E0\u05D4 \u05D1\u05D9\u05D9\u05D8\u05D9\u05DD \u05E8\u05D0\u05E9\u05D5\u05E0\u05D9\u05DD. ASCII \u05D1\u05DC\u05D1\u05D3.
  static String describeFile(String path, String? failure) {
    try {
      final file = io.File(path);
      final size = file.lengthSync();
      final raf = file.openSync();
      try {
        final head = raf.readSync(8);
        final hex = [
          for (final b in head) b.toRadixString(16).padLeft(2, '0'),
        ].join();
        return 'reason=${failure ?? 'unknown'}, size=$size, head=$hex';
      } finally {
        raf.closeSync();
      }
    } catch (e) {
      return 'reason=${failure ?? 'unknown'}, stat=${e.runtimeType}';
    }
  }

  static Uint8List? boundedBytes(ArchiveFile file, int limit) {
    final raw = file.rawContent;
    if (raw == null) return Uint8List(0);
    final stored = raw.getStream(decompress: false).toUint8List();
    if (stored.length > limit) return null;
    if (!raw.isCompressed) return stored;
    if (file.compression != CompressionType.deflate) return null;
    final sink = _CappedSink(limit);
    try {
      final conversion =
          io.ZLibCodec(raw: true).decoder.startChunkedConversion(sink);
      conversion.add(stored);
      conversion.close();
    } on _LimitExceeded {
      return null;
    }
    return sink.takeBytes();
  }
}

class ManifestRead {
  const ManifestRead(this.manifest, this.failure);
  const ManifestRead.failed(String this.failure) : manifest = null;

  final Map<String, dynamic>? manifest;
  final String? failure;
}

class _LimitExceeded implements Exception {
  const _LimitExceeded();
}

class _CappedSink implements Sink<List<int>> {
  _CappedSink(this.limit);

  final int limit;
  final BytesBuilder _out = BytesBuilder();

  @override
  void add(List<int> data) {
    _out.add(data);
    if (_out.length > limit) throw const _LimitExceeded();
  }

  @override
  void close() {}

  Uint8List takeBytes() => _out.takeBytes();
}
