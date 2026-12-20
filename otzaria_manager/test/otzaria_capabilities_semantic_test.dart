import 'package:otzaria_manager/otzaria_manager.dart';
import 'package:test/test.dart';

void main() {
  const exe = '/opt/otzaria/otzaria';
  OtzariaCapabilities? file(Map<String, Object?> json) =>
      OtzariaCapabilities.fromJson({'exePath': exe, ...json});

  bool declares(
    OtzariaCapabilities? capabilities, {
    String? launch = exe,
    String? installed,
  }) =>
      OtzariaCapabilities.declaresSemanticFromMirror(
        capabilities: capabilities,
        launchPath: launch,
        installedVersion: installed,
      );

  test('semanticFromMirror is read as a number', () {
    expect(file({'semanticFromMirror': 1})!.semanticFromMirror, 1);
    expect(file({'semanticFromMirror': '1'})!.semanticFromMirror, isNull);
    expect(file({})!.semanticFromMirror, isNull);
  });

  test('a file that declares it speaks for the exe it names', () {
    final capabilities = file({'semanticFromMirror': 1, 'appVersion': '1.2.3'});
    expect(declares(capabilities, installed: '1.2.3'), isTrue);
    expect(
      declares(capabilities),
      isFalse,
      reason: 'an installed version that is not known vouches for nothing',
    );
  });

  test('no capability, zero, or no file: not declared', () {
    expect(declares(null), isFalse);
    expect(declares(file({})), isFalse);
    expect(declares(file({'semanticFromMirror': 0})), isFalse);
  });

  test('a file for another exe, or without one, is not trusted', () {
    final capabilities = file({'semanticFromMirror': 1});
    expect(declares(capabilities, launch: '/other/otzaria'), isFalse);
    expect(declares(capabilities, launch: null), isFalse);
    expect(
      declares(
        const OtzariaCapabilities(semanticFromMirror: 1, appVersion: '1.2.3'),
      ),
      isFalse,
    );
  });

  test('an older app\'s file does not speak for a newer installed one', () {
    final capabilities = file({
      'semanticFromMirror': 1,
      'appVersion': '1.2.3',
      'buildNumber': 12,
    });
    expect(declares(capabilities, installed: '1.2.4'), isFalse);
    expect(declares(capabilities, installed: '1.2.3+13'), isFalse);
    expect(declares(capabilities, installed: '1.2.3+12'), isTrue);
    expect(
      declares(file({'semanticFromMirror': 1}), installed: '1.2.3'),
      isFalse,
      reason: 'a file that names no version cannot vouch for one',
    );
  });
}
