import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plugins_manager/plugins_manager.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late Directory temp;
  late PluginMirrorStore store;
  late PluginStoreClient client;
  late StorePlugin plugin;
  final requests = <String>[];
  final catalog = {
    'id': 'p',
    'name': 'P',
    'version': '1.0.0',
    'hasService': true,
    'downloadUrl': '/api/plugins/p/download',
  };
  const base = 'https://otzaria.test';
  var published = true;
  var revision = 1;

  Map<String, dynamic> service() => {
        'pluginUid': 'p',
        'current': {
          'pluginVersion': '1.0.0',
          'serviceVersion': '1.0.$revision',
          'serviceRange': {'min': '1.0.0', 'max': null},
          'platforms': [
            {
              'os': 'windows',
              'arch': 'x64',
              'name': 'setup.exe',
              'size': 1,
              'sha256': sha256.convert([revision]).toString(),
              'downloadUrl': '/service/$revision/setup.exe',
            },
          ],
        },
      };

  setUp(() async {
    temp = createTempDir();
    store = PluginMirrorStore(temp.path);
    requests.clear();
    published = true;
    revision = 1;
    client = PluginStoreClient(
        baseUrl: base,
        client: MockClient((request) async {
          final path = request.url.path;
          requests.add(path);
          if (path == '/api/plugins') return jsonResponse([catalog]);
          if (path == '/api/service-plugins/p') {
            return published ? jsonResponse(service()) : http.Response('', 404);
          }
          if (path == '/service/$revision/setup.exe') {
            return http.Response.bytes([revision], 200);
          }
          throw StateError('Unexpected request: $path');
        }));
    plugin = StorePlugin.fromApi(catalog, base).copyWith(localFiles: {
      '1.0.0': const PluginLocalFile(
          relativePath: 'p.otzplugin',
          fileName: 'p.otzplugin',
          ext: 'otzplugin',
          size: 1,
          sourceUrl: '$base/api/plugins/p/download'),
    });
    await store.save(PluginCatalog(plugins: [plugin]));
    await File(store.absolutePath('p.otzplugin')).writeAsBytes([1]);
  });
  tearDown(() {
    client.dispose();
    deleteTempDir(temp);
  });

  Future<PluginsOnlineStatus> peek(String os,
          {PluginDownloadFilter filter = PluginDownloadFilter.none}) =>
      PluginOnlinePeek(store: store, client: client, hostOs: os)
          .peek(filter: filter);

  Future<void> sync(String os) async {
    final outcome = await PluginServiceSync(
            client: client, mirror: PluginServiceMirror(store), hostOs: os)
        .sync([plugin]);
    expect(outcome.failed, isEmpty);
  }

  test('the same drive requests missing Windows bytes after a macOS sync',
      () async {
    await sync('macos');
    expect((await peek('macos')).hasUpdates, isFalse);
    requests.clear();
    final pending = await peek('windows');
    expect(pending.missingPlugins, ['P']);
    expect(pending.pendingBytes, 1);
    expect(requests, ['/api/plugins', '/api/service-plugins/p']);
    await sync('windows');
    expect((await peek('windows')).hasUpdates, isFalse);

    final mirror = PluginServiceMirror(store);
    final file = (await mirror.load('p'))!.current.installers.single;
    await File(mirror.absolutePath(file.localPath!)).delete();
    expect((await peek('windows')).missingPlugins, ['P']);
  });

  test(
      'metadata changes are visible even with an unchanged catalog and plugin file',
      () async {
    await sync('windows');
    final before = await File(store.catalogPath).readAsString();
    revision++;
    requests.clear();
    final pending = await peek('windows');
    expect(pending.hasUpdates, isTrue);
    expect(pending.pendingBytes, 1);
    expect(requests, ['/api/plugins', '/api/service-plugins/p']);
    expect(await File(store.catalogPath).readAsString(), before);
    expect((await PluginServiceMirror(store).load('p'))!.current.serviceVersion,
        '1.0.1');
    await sync('windows');
    expect((await peek('windows')).hasUpdates, isFalse);
  });

  test(
      'a withdrawn service requests one sync, and filtered plugins make no service request',
      () async {
    await sync('windows');
    published = false;
    expect((await peek('windows')).hasUpdates, isTrue);
    await sync('windows');
    expect((await peek('windows')).hasUpdates, isFalse);
    requests.clear();
    final status = await peek('windows',
        filter: const PluginDownloadFilter(decisions: {'p': false}));
    expect(status.hasUpdates, isFalse);
    expect(requests, ['/api/plugins']);
  });
}
