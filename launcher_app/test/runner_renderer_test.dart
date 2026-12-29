import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  // issue #440: עם Impeller אין נפילה לציור בתוכנה, והחלון לא נפתח כלל.
  test('the Windows runner turns Impeller off before creating the engine', () {
    final source = File('windows/runner/main.cpp').readAsStringSync();
    final off = source.indexOf(
      RegExp(
        r'^\s*project\.set_impeller_switch\(flutter::ImpellerSwitch::Disabled\);',
        multiLine: true,
      ),
    );
    final engine = source.indexOf('FlutterWindow window(project);');

    expect(off, isNonNegative);
    expect(engine, greaterThan(off));
  });
}
