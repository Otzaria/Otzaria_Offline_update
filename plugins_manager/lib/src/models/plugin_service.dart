import 'package:equatable/equatable.dart';

/// גרסה `x.y.z` מספרית בלבד, כמו בחוזה של האתר; כל דבר אחר הוא `null`.
List<int>? parseServiceVersion(Object? value) {
  if (value is! String) return null;
  final parts = value.split('.');
  if (parts.length != 3) return null;
  final numbers = <int>[];
  for (final part in parts) {
    if (!RegExp(r'^(0|[1-9]\d{0,5})$').hasMatch(part)) return null;
    numbers.add(int.parse(part));
  }
  return numbers;
}

int _compare(List<int> a, List<int> b) {
  for (var i = 0; i < 3; i++) {
    if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
  }
  return 0;
}

/// טווח גרסאות השירות שהתוסף עובד איתו; `max == null` — ללא תקרה.
class ServiceRange extends Equatable {
  const ServiceRange({required this.min, this.max});

  final String min;
  final String? max;

  bool contains(String version) {
    final v = parseServiceVersion(version);
    final low = parseServiceVersion(min);
    if (v == null || low == null || _compare(v, low) < 0) return false;
    if (max == null) return true;
    final high = parseServiceVersion(max);
    return high != null && _compare(v, high) <= 0;
  }

  static ServiceRange? fromJson(Object? json) {
    if (json is! Map) return null;
    final min = json['min'];
    if (parseServiceVersion(min) == null) return null;
    final max = json['max'];
    return ServiceRange(
      min: min as String,
      max: parseServiceVersion(max) == null ? null : max as String,
    );
  }

  Map<String, dynamic> toJson() => {'min': min, 'max': max};

  @override
  List<Object?> get props => [min, max];
}

/// מתקין אחד של השירות למערכת ולמעבד מסוימים.
class ServiceInstallerFile extends Equatable {
  const ServiceInstallerFile({
    required this.os,
    required this.arch,
    required this.name,
    required this.size,
    required this.downloadUrl,
    this.minOs = '',
    this.port,
    this.localPath,
  });

  final String os;
  final String arch;
  final String name;
  final int size;
  final String downloadUrl;
  final String minOs;

  /// הפורט שהשירות מצהיר עליו ב-`127.0.0.1` לזיהוי.
  final int? port;

  /// יחסי ל-`plugins/services/`, עם `/`. `null` = לא ירד.
  final String? localPath;

  ServiceInstallerFile withLocalPath(String? path) => ServiceInstallerFile(
        os: os,
        arch: arch,
        name: name,
        size: size,
        downloadUrl: downloadUrl,
        minOs: minOs,
        port: port,
        localPath: path,
      );

  static ServiceInstallerFile? fromJson(Object? json) {
    if (json is! Map) return null;
    final os = json['os'];
    final name = json['name'];
    final url = json['downloadUrl'];
    if (os is! String || name is! String || url is! String) return null;
    if (name.isEmpty || url.isEmpty) return null;
    final port = json['port'];
    final local = json['localPath'];
    return ServiceInstallerFile(
      os: os,
      arch: json['arch'] is String ? json['arch'] as String : '',
      name: name,
      size: json['size'] is int ? json['size'] as int : 0,
      downloadUrl: url,
      minOs: json['minOs'] is String ? json['minOs'] as String : '',
      port: port is int && port >= 1024 && port <= 65535 ? port : null,
      localPath: local is String && local.isNotEmpty ? local : null,
    );
  }

  Map<String, dynamic> toJson() => {
        'os': os,
        'arch': arch,
        'name': name,
        'size': size,
        'downloadUrl': downloadUrl,
        'minOs': minOs,
        if (port != null) 'port': port,
        if (localPath != null) 'localPath': localPath,
      };

  @override
  List<Object?> get props =>
      [os, arch, name, size, downloadUrl, minOs, port, localPath];
}

/// גרסה אחת של השירות: המתקינים שלה והטווח שהתוסף מצפה לו.
class ServiceBuild extends Equatable {
  const ServiceBuild({
    required this.serviceVersion,
    required this.installers,
    this.pluginVersion = '',
    this.range,
  });

  final String serviceVersion;
  final String pluginVersion;
  final ServiceRange? range;
  final List<ServiceInstallerFile> installers;

  List<ServiceInstallerFile> forOs(String os) => [
        for (final file in installers)
          if (file.os == os) file,
      ];

  ServiceBuild copyWith({List<ServiceInstallerFile>? installers}) =>
      ServiceBuild(
        serviceVersion: serviceVersion,
        pluginVersion: pluginVersion,
        range: range,
        installers: installers ?? this.installers,
      );

  static ServiceBuild? fromJson(Object? json) {
    if (json is! Map) return null;
    final version = json['serviceVersion'];
    if (parseServiceVersion(version) == null) return null;
    final raw = json['platforms'] ?? json['installers'];
    return ServiceBuild(
      serviceVersion: version as String,
      pluginVersion: json['pluginVersion'] is String
          ? json['pluginVersion'] as String
          : '',
      range: ServiceRange.fromJson(json['serviceRange']),
      installers: [
        if (raw is List)
          for (final item in raw)
            if (ServiceInstallerFile.fromJson(item) case final file?) file,
      ],
    );
  }

  Map<String, dynamic> toJson() => {
        'serviceVersion': serviceVersion,
        'pluginVersion': pluginVersion,
        'serviceRange': range?.toJson(),
        'installers': [for (final file in installers) file.toJson()],
      };

  @override
  List<Object?> get props => [serviceVersion, pluginVersion, range, installers];
}

/// מה שהאתר יודע על השירות של תוסף (`/api/service-plugins/<id>`).
class PluginServiceInfo extends Equatable {
  const PluginServiceInfo({
    required this.pluginId,
    required this.serviceId,
    required this.current,
  });

  final String pluginId;

  /// מה שהשירות מצהיר עליו ב-`/.well-known/otzaria-service`.
  final String serviceId;
  final ServiceBuild current;

  PluginServiceInfo withCurrent(ServiceBuild build) => PluginServiceInfo(
        pluginId: pluginId,
        serviceId: serviceId,
        current: build,
      );

  /// כתובות היחסיות מהאתר נשארות כפי שהן; ההורדה מושלמת מול בסיס האתר.
  static PluginServiceInfo? fromApi(String pluginId, Object? json) {
    if (json is! Map) return null;
    final current = ServiceBuild.fromJson(json['current']);
    if (current == null) return null;
    final detection = json['detection'];
    final id =
        (detection is Map ? detection['serviceId'] : null) ?? json['pluginUid'];
    if (id is! String || id.isEmpty) return null;
    return PluginServiceInfo(
      pluginId: pluginId,
      serviceId: id,
      current: current,
    );
  }

  static PluginServiceInfo? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['pluginId'];
    final serviceId = json['serviceId'];
    final current = ServiceBuild.fromJson(json['current']);
    if (id is! String || serviceId is! String || current == null) return null;
    return PluginServiceInfo(
      pluginId: id,
      serviceId: serviceId,
      current: current,
    );
  }

  Map<String, dynamic> toJson() => {
        'pluginId': pluginId,
        'serviceId': serviceId,
        'current': current.toJson(),
      };

  @override
  List<Object?> get props => [pluginId, serviceId, current];
}
