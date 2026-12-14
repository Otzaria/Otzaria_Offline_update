import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'library_state_store.dart';

/// What one [cleanSemanticLegacyLeftovers] pass did.
class SemanticLegacyCleanupResult {
  const SemanticLegacyCleanupResult({this.deleted = 0, this.failed = 0});

  final int deleted;
  final int failed;
}

const _oldGenerationIds = {'round2', 'qa491'};

const _oldModelFolders = {'meivin-round2-onnx', 'meivin-qa491-onnx'};

const _oldFamilyIds = {
  'ArieLLL123/judaic-semantic-round2-onnx-zayit@1ec8dc68888bcea774ae9f735b2fe7cd9dc7f3ca',
  'otzaria/Meivin-Embed-QA491-native256',
};

final _generationDir = RegExp(r'^v(\d+)-[A-Za-z0-9._+-]+$');
final _sidecarSuffix = RegExp(r'^(resume|segments(\.tmp)?|seg-\d+|tmp)$');
final _liveSidecar = RegExp(r'\.(resume|segments(\.tmp)?|seg-\d+)$');
final _oldReleaseTag = RegExp(r'^vectors-(qa491-)?(windows-)?(delta-)?v\d+-');

/// A download sidecar touched within this window may belong to a download
/// running right now, here or on another computer sharing the drive.
const _sidecarFresh = Duration(hours: 1);

/// Deletes what the old model design (round2 / qa491, anchor and windows
/// families, deltas) left behind, matched by exact known names and ids only.
/// Never throws; a failed deletion is logged and skipped. Does nothing when
/// [readOnly]; stops at once when [busy] turns true (a download started).
Future<SemanticLegacyCleanupResult> cleanSemanticLegacyLeftovers({
  String? mirrorDir,
  LibraryStateStore? stateStore,
  required bool readOnly,
  bool Function()? busy,
  void Function(String message)? log,
}) async {
  if (readOnly) return const SemanticLegacyCleanupResult();
  final cleaner = _Cleaner(log, busy);
  if (mirrorDir != null) {
    await cleaner.guard('mirror', () => cleaner.mirror(mirrorDir));
  }
  if (stateStore != null && !cleaner.halted) {
    await cleaner.guard('state', () => cleaner.state(stateStore));
  }
  return SemanticLegacyCleanupResult(
    deleted: cleaner.deleted,
    failed: cleaner.failed,
  );
}

class _Cleaner {
  _Cleaner(this._log, this._busy);

  final void Function(String message)? _log;
  final bool Function()? _busy;
  int deleted = 0;
  int failed = 0;
  bool halted = false;

  void _say(String message) {
    try {
      _log?.call('semantic.legacyCleanup $message');
    } on Object {
      // Logging must never break the cleanup.
    }
  }

  bool _stop() {
    if (!halted && (_busy?.call() ?? false)) {
      halted = true;
      _say('stopped: a download started');
    }
    return halted;
  }

  Future<void> guard(String what, Future<void> Function() body) async {
    try {
      await body();
    } on Object catch (error) {
      failed++;
      _say('$what skipped: $error');
    }
  }

  static bool _isLink(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) ==
      FileSystemEntityType.link;

  /// A link anywhere below, or (with [sidecars]) a download sidecar touched
  /// recently: either makes deleting the tree unsafe.
  Future<bool> _holdsUnsafe(String dir, {required bool sidecars}) async {
    final now = DateTime.now();
    await for (final e in Directory(
      dir,
    ).list(recursive: true, followLinks: false)) {
      if (e is Link) return true;
      if (sidecars && e is File && _liveSidecar.hasMatch(p.basename(e.path))) {
        if (now.difference((await e.stat()).modified) < _sidecarFresh) {
          return true;
        }
      }
    }
    return false;
  }

  Future<bool> _remove(
    String root,
    FileSystemEntity entity, {
    bool recursive = false,
  }) async {
    final path = entity.path;
    if (_stop() || !p.isWithin(root, path) || _isLink(path)) return false;
    try {
      if (recursive && await _holdsUnsafe(path, sidecars: true)) {
        _say('kept $path: holds a link or a recent download file');
        return false;
      }
      if (recursive && entity is Directory) {
        await for (final child in entity.list(followLinks: false)) {
          if (p.extension(child.path).toLowerCase() == '.lock') continue;
          await _remove(root, child, recursive: child is Directory);
        }
        if (_stop() || !await entity.list(followLinks: false).isEmpty) {
          return false;
        }
      }
      await entity.delete();
      deleted++;
      _say('deleted $path');
      return true;
    } on Object catch (error) {
      failed++;
      _say('could not delete $path: $error');
      return false;
    }
  }

  Future<void> mirror(String mirrorDir) async {
    final root = Directory(mirrorDir);
    if (!await root.exists()) return;
    final entries = await root.list(followLinks: false).toList();
    for (final entry in entries) {
      if (_stop()) return;
      final name = p.basename(entry.path);
      if (entry is File && name == 'semantic-incompatible.json') {
        if (await _isOldHint(entry)) await _remove(mirrorDir, entry);
      } else if (entry is File && name == 'semantic.json') {
        if (await _isOldManifest(entry)) await _remove(mirrorDir, entry);
      } else if (entry is Directory && _oldModelFolders.contains(name)) {
        await _remove(mirrorDir, entry, recursive: true);
      } else if (entry is Directory && _generationDir.hasMatch(name)) {
        await _generation(mirrorDir, entry);
      }
    }
  }

  /// Only a hint whose every release is an old-design tag; the current design
  /// writes the same file for its own releases.
  Future<bool> _isOldHint(File file) async {
    final Object? value;
    try {
      value = jsonDecode(await file.readAsString());
    } on Object {
      return false;
    }
    final releases = value is Map ? value['releases'] : null;
    return releases is Map &&
        releases.isNotEmpty &&
        releases.keys.every((k) => k is String && _oldReleaseTag.hasMatch(k));
  }

  /// The pre-generation shape (no `plans`) or plans that all name an old
  /// generation; anything else is not known to be old and stays.
  Future<bool> _isOldManifest(File file) async {
    final Object? value;
    try {
      value = jsonDecode(await file.readAsString());
    } on Object {
      return false;
    }
    if (value is! Map || value['libraryVersion'] is! int) return false;
    final plans = value['plans'];
    if (plans == null) return value['manifestName'] is String;
    return plans is List &&
        plans.isNotEmpty &&
        plans.every(
          (plan) =>
              plan is Map && _oldGenerationIds.contains(plan['generation']),
        );
  }

  Future<void> _generation(String mirrorDir, Directory generation) async {
    var touched = deleted;
    for (final folder in _oldModelFolders) {
      final dir = Directory(p.join(generation.path, folder));
      if (await dir.exists()) await _remove(mirrorDir, dir, recursive: true);
    }
    final vectors = Directory(p.join(generation.path, 'vectors'));
    if (await vectors.exists() && !_isLink(vectors.path)) {
      if (await _holdsUnsafe(vectors.path, sidecars: true)) {
        _say('kept ${vectors.path}: holds a link or a recent download file');
      } else {
        await _oldVectors(mirrorDir, vectors);
        if (!halted && await vectors.list(followLinks: false).isEmpty) {
          await _remove(mirrorDir, vectors);
        }
      }
    }
    touched = deleted - touched;
    if (!halted &&
        touched > 0 &&
        await generation.list(followLinks: false).isEmpty) {
      await _remove(mirrorDir, generation);
    }
  }

  /// A vectors manifest is old when its model family is one of the old ones;
  /// its listed files go too unless a manifest of another family lists them.
  Future<void> _oldVectors(String mirrorDir, Directory vectors) async {
    final files = [
      for (final e in await vectors.list(followLinks: false).toList())
        if (e is File) e,
    ];
    final oldManifests = <File>[];
    final oldNames = <String>{};
    final keepNames = <String>{};
    for (final file in files) {
      final name = p.basename(file.path);
      if (p.extension(name).toLowerCase() != '.json') continue;
      final Object? json;
      try {
        json = jsonDecode(await file.readAsString());
      } on Object {
        continue;
      }
      if (json is! Map) continue;
      final identity = json['identity'];
      final model = identity is Map ? identity['model'] : null;
      final listed = <String>{
        if (json['files'] is List)
          for (final f in json['files'] as List)
            if (f is Map && f['file'] is String) f['file'] as String,
      };
      if (model is Map && _oldFamilyIds.contains(model['family_id'])) {
        oldManifests.add(file);
        oldNames.addAll(listed);
      } else {
        keepNames
          ..add(name)
          ..addAll(listed);
      }
    }
    if (oldManifests.isEmpty) return;
    bool isOldAsset(String name) {
      for (final base in oldNames) {
        if (keepNames.contains(base)) continue;
        if (name == base) return true;
        if (name.startsWith('$base.') &&
            _sidecarSuffix.hasMatch(name.substring(base.length + 1))) {
          return true;
        }
      }
      return false;
    }

    for (final file in files) {
      final name = p.basename(file.path);
      if (p.extension(name).toLowerCase() == '.lock') continue;
      if (oldManifests.any((m) => m.path == file.path) || isOldAsset(name)) {
        await _remove(mirrorDir, file);
      }
    }
  }

  Future<void> state(LibraryStateStore store) async {
    if (_stop()) return;
    final count = await store.removeSemanticRecords(
      (record) =>
          _oldGenerationIds.contains(record['generation']) ||
          _oldGenerationIds.contains(record['setGeneration']),
    );
    if (count == 0) return;
    deleted += count;
    _say('dropped $count old machine record(s)');
  }
}
