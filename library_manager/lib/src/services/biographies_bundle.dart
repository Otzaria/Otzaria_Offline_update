import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha1, sha256;
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:otzaria_manager/otzaria_manager.dart' show OtzariaCapabilities;

import 'atomic_file.dart' show writeStringAtomically;
import 'companion_assets.dart';

/// Validates the application gzip without changing the bytes Otzaria will read.
Future<void> validateBiographiesBundle(String path, String releaseTag) async {
  final bundle = await _readBundle(path);
  if (releaseTag.isEmpty ||
      bundle?.version != 1 ||
      bundle?.release != releaseTag) {
    final strings = AppL10n.strings.libraryDomain;
    throw FormatException(
      strings.companionExtractionFailed(strings.companionBiographiesName),
    );
  }
}

final _numberedRelease = RegExp(r'^[vV]?\d+(?:\.\d+)*$');

final _sha256Hex = RegExp(r'^[0-9a-fA-F]{64}$');

bool validBiographyMirrorEntry(
  CompanionAsset asset,
  CompanionMirrorEntry entry,
) =>
    entry.size > 0 &&
    _sha256Hex.hasMatch(entry.sha256 ?? '') &&
    (asset == CompanionAsset.biographies
        ? (entry.tag?.trim().isNotEmpty ?? false)
        : entry.size <= (8 << 20) &&
              entry.version != null &&
              entry.version! > 0 &&
              entry.version! <= 8640000000000);

Future<bool> biographiesUpToDate(
  String path,
  CompanionMirrorEntry entry,
) async {
  final file = File(path);
  final tag = entry.tag;
  if (tag == null || tag.isEmpty || !await file.exists()) return false;
  final stamped = await _readMarker('$path.version');
  final expected = entry.sha256;
  final sizeMatches = entry.size <= 0 || await file.length() == entry.size;
  if (stamped == tag && expected != null && sizeMatches) {
    if ((await sha256.bind(file.openRead()).first).toString() ==
        expected.toLowerCase()) {
      return true;
    }
  }
  // The app replaces the gzip before writing its marker. Its payload identifies
  // a newer install even if a previous run stopped between those two writes.
  final bundle = await _readBundle(path);
  if (bundle == null) return false;
  if (bundle.version > 1) return true;
  if (bundle.release == tag) {
    return expected == null && sizeMatches && stamped == tag;
  }
  if (!_numberedRelease.hasMatch(bundle.release) ||
      !_numberedRelease.hasMatch(tag)) {
    return true;
  }
  return OtzariaCapabilities.compareAppVersions(bundle.release, tag) > 0;
}

typedef _Bundle = ({String release, int version});

Future<_Bundle?> _readBundle(String path) => Isolate.run(() async {
  // A damaged or mislabeled USB file must not expand without limit in memory.
  const maxJsonBytes = 64 << 20;
  final bytes = BytesBuilder(copy: false);
  try {
    await for (final chunk in File(path).openRead().transform(gzip.decoder)) {
      if (chunk.length > maxJsonBytes - bytes.length) return null;
      bytes.add(chunk);
    }
    final raw = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (raw case {
      'format': 'biographies-app',
      'version': final int version,
      'release': final String release,
    } when version > 1 && release.isNotEmpty) {
      return (release: release, version: version);
    }
    if (raw is! Map ||
        (raw['eras'] != null && raw['eras'] is! List) ||
        (raw['built'] != null && raw['built'] is! String)) {
      return null;
    }
    if (raw case {
      'format': 'biographies-app',
      'version': final int version,
      'release': final String release,
      'entries': final List entries,
    } when release.trim().isNotEmpty && version == 1 && entries.isNotEmpty) {
      final ids = <String>{};
      for (final entry in entries) {
        if (entry case {'id': final String id, 'name': final String name}
            when id.trim().isNotEmpty &&
                name.trim().isNotEmpty &&
                ids.add(id.trim())) {
          continue;
        }
        return null;
      }
      return (release: release, version: version);
    }
  } on FormatException {
    return null;
  }
  return null;
});

String biographyLinksStamp(CompanionMirrorEntry entry) {
  final digest = entry.sha256;
  final version = entry.version;
  if (version == null || version <= 0 || digest == null || digest.isEmpty) {
    return '';
  }
  return '$version|${digest.toLowerCase()}';
}

Future<int?> _linksVersion(String path) async {
  try {
    final raw = jsonDecode(await File(path).readAsString());
    if (raw is! Map || raw['version'] is! int) return null;
    if (raw['version'] != 1) return raw['version'] as int;
    final authors = raw['authors'];
    if (authors is! Map<String, dynamic>) return null;
    for (final author in authors.entries) {
      final id = author.value;
      if (author.key.isEmpty ||
          author.key != author.key.trim() ||
          id is! String ||
          id.isEmpty ||
          id != id.trim()) {
        return null;
      }
    }
    return 1;
  } on FormatException {
    return null;
  }
}

Future<void> validateBiographyLinks(String path) async {
  if (await _linksVersion(path) != 1) {
    final strings = AppL10n.strings.libraryDomain;
    throw FormatException(
      strings.companionExtractionFailed(strings.companionBiographyLinksName),
    );
  }
}

Future<bool> biographyLinksUpToDate(
  String path,
  CompanionMirrorEntry entry,
) async {
  final file = File(path);
  final version = entry.version;
  if (!await file.exists() ||
      version == null ||
      biographyLinksStamp(entry).isEmpty) {
    return false;
  }
  final digest = (await sha256.bind(file.openRead()).first).toString();
  if (digest == entry.sha256!.toLowerCase()) return true;
  final schema = await _linksVersion(path);
  if (schema == null || schema <= 0) return false;
  if (schema > 1) return true;
  final stamp = (await _readMarker('$path.version'))?.split('|');
  final recorded = stamp != null && stamp.length == 2 && stamp[1] == digest
      ? int.tryParse(stamp.first)
      : null;
  if (recorded != null && recorded != version) return recorded > version;
  final previous = entry.previousBlobSha1;
  if (previous != null) {
    final length = await file.length();
    Stream<List<int>> gitBlob() async* {
      yield ascii.encode('blob $length\x00');
      yield* file.openRead();
    }

    if ((await sha1.bind(gitBlob()).first).toString() == previous) return false;
  }
  if (recorded == version) return true;
  // אוצריא עצמה כותבת את המיפוי בלי תג. תאריך הפרסום שבכונן הוא חסם
  // לעותק מקומי שאיננו יודעים לזהות לפי חתימתו.
  final published = DateTime.fromMillisecondsSinceEpoch(
    version * 1000,
    isUtc: true,
  );
  return !(await file.lastModified()).isBefore(published);
}

Future<String?> _readMarker(String path) async {
  final file = File(path);
  if (!await file.exists()) return null;
  try {
    return (await file.readAsString()).trim();
  } on FormatException {
    return null;
  }
}

/// אוצריא עשויה להתעדכן לאחר קריסת הלאנצ׳ר ולפני שחזור העסקה הישנה.
Future<bool> keepNewerBiographyInstall(
  CompanionAsset asset,
  String target,
  Directory backup,
  CompanionMirrorEntry? mirror,
) async {
  final current = File(target);
  if (!await current.exists()) return false;
  final journal = File('${backup.path}/state.json');
  final externalWrite = (await current.lastModified()).isAfter(
    await journal.lastModified(),
  );
  final saved = File('${backup.path}/0');
  if (asset == CompanionAsset.biographies) {
    final live = await _readBundle(target);
    if (live == null ||
        (!externalWrite &&
            live.version == 1 &&
            !_laterRelease(live.release, mirror?.tag))) {
      return false;
    }
    final old = await saved.exists() ? await _readBundle(saved.path) : null;
    if (old != null &&
        (old.version > live.version ||
            (old.version == live.version &&
                !_laterRelease(live.release, old.release)))) {
      return false;
    }
    // The app writes the gzip first. Finish its marker before retiring the backup.
    if (await _readMarker('$target.version') != live.release) {
      await writeStringAtomically('$target.version', live.release);
    }
    return true;
  }
  final currentSchema = await _linksVersion(target);
  if (currentSchema == null || currentSchema < 1) return false;
  final savedSchema = await saved.exists()
      ? await _linksVersion(saved.path)
      : null;
  if (currentSchema > 1 && currentSchema > (savedSchema ?? 0)) return true;
  if ((savedSchema ?? 0) > currentSchema) return false;
  final digest = (await sha256.bind(current.openRead()).first).toString();
  final liveVersion = await _mapTime(current, '$target.version', digest);
  final newerThanMirror =
      mirror?.version != null &&
      mirror?.sha256 != digest &&
      liveVersion.isAfter(
        DateTime.fromMillisecondsSinceEpoch(
          mirror!.version! * 1000,
          isUtc: true,
        ),
      );
  if (!externalWrite && !newerThanMirror) return false;
  if (savedSchema == null) {
    return true;
  }
  final oldDigest = (await sha256.bind(saved.openRead()).first).toString();
  return oldDigest != digest &&
      liveVersion.isAfter(await _mapTime(saved, '${backup.path}/1', oldDigest));
}

bool _laterRelease(String tag, String? prior) =>
    prior != null &&
    _numberedRelease.hasMatch(tag) &&
    _numberedRelease.hasMatch(prior) &&
    OtzariaCapabilities.compareAppVersions(tag, prior) > 0;

Future<DateTime> _mapTime(File file, String marker, String digest) async {
  final stamp = (await _readMarker(marker))?.split('|');
  if (stamp != null && stamp.length == 2 && stamp[1] == digest) {
    final version = int.tryParse(stamp.first);
    if (version != null) {
      return DateTime.fromMillisecondsSinceEpoch(version * 1000, isUtc: true);
    }
  }
  return file.lastModified();
}
