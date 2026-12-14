import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/plugin_service.dart';

enum ServiceDetectionStatus { compatible, incompatible, unknown }

class ServiceDetection {
  const ServiceDetection(this.status, [this.version]);

  static const ServiceDetection unknown =
      ServiceDetection(ServiceDetectionStatus.unknown);

  final ServiceDetectionStatus status;
  final String? version;
}

/// בודק אם השירות כבר פועל במחשב הזה, בדיוק כמו אתר אוצריא:
/// `GET http://127.0.0.1:<port>/.well-known/otzaria-service`. הכתובת מקומית,
/// ולכן הבדיקה עובדת גם בלי אינטרנט.
class PluginServiceDetector {
  PluginServiceDetector({
    http.Client? client,
    this.timeout = const Duration(milliseconds: 2500),
  }) : _client = client ?? http.Client();

  static const int protocolVersion = 1;
  static const int maxBodyBytes = 4096;

  final http.Client _client;
  final Duration timeout;

  Future<ServiceDetection> detect(
    PluginServiceInfo info, {
    String? hostOs,
  }) async {
    final os = hostOs ?? Platform.operatingSystem;
    final ports = {
      for (final file in info.current.forOs(os))
        if (file.port != null) file.port!,
    };
    if (ports.isEmpty) return ServiceDetection.unknown;
    final results = await Future.wait([
      for (final port in ports) _probe(port, info),
    ]);
    return results.firstWhere(
      (r) => r.status == ServiceDetectionStatus.compatible,
      orElse: () => results.firstWhere(
        (r) => r.status == ServiceDetectionStatus.incompatible,
        orElse: () => ServiceDetection.unknown,
      ),
    );
  }

  Future<ServiceDetection> _probe(int port, PluginServiceInfo info) async {
    final abort = Completer<void>();
    try {
      return await _readPort(port, info, abort.future).timeout(timeout);
    } catch (_) {
      return ServiceDetection.unknown;
    } finally {
      abort.complete();
    }
  }

  Future<ServiceDetection> _readPort(
      int port, PluginServiceInfo info, Future<void> abort) async {
    final request = http.AbortableRequest(
      'GET',
      Uri.parse('http://127.0.0.1:$port/.well-known/otzaria-service'),
      abortTrigger: abort,
    )..followRedirects = false;
    final streamed = await _client.send(request).timeout(timeout);
    if (streamed.statusCode != 200 ||
        (streamed.contentLength ?? 0) > maxBodyBytes) {
      await streamed.stream.listen((_) {}).cancel();
      return ServiceDetection.unknown;
    }
    final bytes = <int>[];
    await for (final chunk in streamed.stream.timeout(timeout)) {
      if (bytes.length + chunk.length > maxBodyBytes) {
        return ServiceDetection.unknown;
      }
      bytes.addAll(chunk);
    }
    final json = jsonDecode(utf8.decode(bytes));
    if (json is! Map ||
        json['protocolVersion'] != protocolVersion ||
        json['serviceId'] != info.serviceId) {
      return ServiceDetection.unknown;
    }
    final version = json['serviceVersion'];
    if (parseServiceVersion(version) == null) return ServiceDetection.unknown;
    final range = info.current.range;
    final ok = range != null && range.contains(version as String);
    return ServiceDetection(
      ok
          ? ServiceDetectionStatus.compatible
          : ServiceDetectionStatus.incompatible,
      version as String,
    );
  }

  void dispose() => _client.close();
}
