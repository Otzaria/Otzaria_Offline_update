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
    this.smartSearchOffer,
  });

  final LibraryMirrorHandoff handoff;
  final String dbPath;
  final int? fromVersion;
  final int? latestVersion;
  final String? latestContentTag;

  /// The `SmartSearchDriveSet.id` handed over; the database was current then.
  final String? smartSearchOffer;

  Map<String, Object?> toJson() => {
        'request': handoff.requestId,
        'at': handoff.handedOffAt.toUtc().toIso8601String(),
        'dataRoot': handoff.dataRoot,
        'dbPath': dbPath,
        'fromVersion': fromVersion,
        'latestVersion': latestVersion,
        'latestContentTag': latestContentTag,
        if (smartSearchOffer != null) 'smartSearchOffer': smartSearchOffer,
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
    final offer = json['smartSearchOffer'];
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
      smartSearchOffer: offer is String ? offer : null,
    );
  }
}

/// The pending handoff of this machine — its Otzaria, so keyed per machine
/// (AGENTS §5.3); read on the next launch if the tool closed meanwhile. Beside
/// it, the smart-search offer that this Otzaria already answered.
class LibraryHandoffStore {
  LibraryHandoffStore(String stateFilesDir,
      {Future<String> Function()? machineKey})
      : _store = JsonStateStore(p.join(stateFilesDir, fileName)),
        _machineKey = machineKey ?? LibraryStateStore.currentMachineKey;

  static const String fileName = 'library_handoff.json';
  static const String _pendingKey = 'machines';
  static const String _answeredKey = 'answeredSmartSearch';

  final JsonStateStore _store;
  final Future<String> Function() _machineKey;

  Future<PendingLibraryHandoff?> load() async =>
      PendingLibraryHandoff.fromJson(await _own(_pendingKey));

  Future<String?> answeredSmartSearch() async {
    final offer = await _own(_answeredKey);
    return offer is String ? offer : null;
  }

  /// Asks which machine this is only when something is recorded: it may start
  /// a process, and this runs on every launch.
  Future<Object?> _own(String field) async {
    final machines = _machines(await _store.load(), field);
    return machines.isEmpty ? null : machines[await _machineKey()];
  }

  Future<void> forgetAnsweredSmartSearch() async {
    final key = await _machineKey();
    await _store.update((json) {
      final answered = _machines(json, _answeredKey);
      if (answered.remove(key) == null) return null;
      return {...json, _answeredKey: answered};
    });
  }

  Future<void> save(PendingLibraryHandoff pending) async {
    final key = await _machineKey();
    await _store.update(
      (json) => {
        ...json,
        _pendingKey: {..._machines(json, _pendingKey), key: pending.toJson()},
      },
      requiredWrite: true,
    );
  }

  /// Only [requestId]'s record: a newer handoff may have replaced it.
  /// [answeredSmartSearch] — its offer, once Otzaria answered it.
  Future<void> clear(String requestId, {String? answeredSmartSearch}) async {
    final key = await _machineKey();
    await _store.update((json) {
      final machines = _machines(json, _pendingKey);
      final own = machines[key];
      if (own is! Map || own['request'] != requestId) return null;
      machines.remove(key);
      return {
        ...json,
        _pendingKey: machines,
        if (answeredSmartSearch != null)
          _answeredKey: {
            ..._machines(json, _answeredKey),
            key: answeredSmartSearch,
          },
      };
    });
  }

  static Map<String, Object?> _machines(
    Map<String, dynamic> json,
    String field,
  ) {
    final machines = json[field];
    return machines is Map ? Map<String, Object?>.from(machines) : {};
  }
}
