import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('mirror contract fixtures retain their bytes with autocrlf enabled',
      () async {
    Future<ProcessResult> git(List<String> args) async {
      final result = await Process.run(Platform.isWindows ? 'git.exe' : 'git',
          ['-c', 'core.longpaths=true', ...args]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      return result;
    }

    final listed = await git([
      'ls-files',
      '--stage',
      '-z',
      '--',
      'library_manager/test/fixtures/mirror_api_otzaria'
    ]);
    final entries = [
      for (final record in (listed.stdout as String).split('\u0000'))
        if (record.isNotEmpty)
          (
            hash: record.split(' ')[1],
            path: record.substring(record.indexOf('\t') + 1)
          )
    ];
    expect(entries, isNotEmpty);
    final checkout = await Directory.systemTemp.createTemp('fixture-checkout-');
    addTearDown(() => checkout.delete(recursive: true));
    final prefix = '${checkout.path.replaceAll(r'\', '/')}/';
    await git([
      '-c',
      'core.autocrlf=true',
      'checkout-index',
      '--force',
      '--prefix=$prefix',
      '--',
      for (final entry in entries) entry.path
    ]);
    final hashed = await git([
      'hash-object',
      '--no-filters',
      '--',
      for (final entry in entries) '$prefix${entry.path}'
    ]);
    final hashes = (hashed.stdout as String).trim().split(RegExp(r'\r?\n'));
    expect(hashes, hasLength(entries.length));
    for (var i = 0; i < entries.length; i++) {
      expect(hashes[i], entries[i].hash, reason: entries[i].path);
    }
  });
}
