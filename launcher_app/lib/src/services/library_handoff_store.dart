import 'package:library_manager/library_manager.dart' show LibraryStateStore;
import 'package:otzaria_manager/otzaria_manager.dart' show LibraryMirrorHandoff;
import 'package:path/path.dart' as p;

import 'json_state_store.dart';

/// A library update handed to Otzaria whose final line was not read yet, with
/// what recording its `completed` needs.
class PendingLibraryHandoff {
  const PendingLibraryHandoff({
    required this.handoff,
    required this.dbPath,
    this.fromVersion,
    this.latestVersion,
    this.latestContentTag,
  });

  final LibraryMirrorHandoff handoff;
  final String dbPath;
  final int? fromVersion;
  final int? latestVersion;
  final String? latestContentTag;

  Map<String, Object?> toJson() => {
        'request': handoff.requestId,
        'at': handoff.handedOffAt.toUtc().toIso8601String(),
        'dataRoot': handoff.dataRoot,
        'dbPath': dbPath,
        'fromVersion': fromVersion,
        'latestVersion': latestVersion,
        'latestContentTag': latestContentTag,
      };

  static PendingLibraryHandoff? fromJson(Object? json) {
    if (json is! Map) return null;
    final request = json['request'];
    final rawAt = json['at'];
    final at = rawAt is String ? DateTime.tryParse(rawAt) : null;
    final dataRoot = json['dataRoot'];
    final dbPath = json['dbPath'];
    if (request is! String ||
        at == null ||
        dataRoot is! String ||
        dbPath is! String) {
      return null;
    }
    int? number(String key) => json[key] is int ? json[key] as int : null;
    final tag = json['latestContentTag'];
    return PendingLibraryHandoff(
      handoff: LibraryMirrorHandoff(
        requestId: request,
        handedOffAt: at.toUtc(),
        dataRoot: dataRoot,
      ),
      dbPath: dbPath,
      fromVersion: number('fromVersion'),
      latestVersion: number('latestVersion'),
      latestContentTag: tag is String ? tag : null,
    );
  }
}

/// The pending handoff of this machine — its Otzaria, so keyed per machine
/// (AGENTS §5.3); read on the next launch if the tool closed meanwhile.
class LibraryHandoffStore {
  LibraryHandoffStore(String stateFilesDir,
      {Future<String> Function()? machineKey})
      : _store = JsonStateStore(p.join(stateFilesDir, fileName)),
        _machineKey = machineKey ?? LibraryStateStore.currentMachineKey;

  static const String fileName = 'library_handoff.json';

  final JsonStateStore _store;
  final Future<String> Function() _machineKey;

  Future<PendingLibraryHandoff?> load() async {
    final machines = (await _store.load())['machines'];
    if (machines is! Map) return null;
    return PendingLibraryHandoff.fromJson(machines[await _machineKey()]);
  }

  Future<void> save(PendingLibraryHandoff pending) async {
    final key = await _machineKey();
    await _store.update(
      (json) => {
        'machines': {..._machines(json), key: pending.toJson()}
      },
      requiredWrite: true,
    );
  }

  /// Only [requestId]'s record: a newer handoff may have replaced it.
  Future<void> clear(String requestId) async {
    final key = await _machineKey();
    await _store.update((json) {
      final machines = _machines(json);
      final own = machines[key];
      if (own is! Map || own['request'] != requestId) return null;
      machines.remove(key);
      return {'machines': machines};
    });
  }

  static Map<String, Object?> _machines(Map<String, dynamic> json) {
    final machines = json['machines'];
    return machines is Map ? Map<String, Object?>.from(machines) : {};
  }
}
