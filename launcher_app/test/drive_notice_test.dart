import 'package:flutter_test/flutter_test.dart';
import 'package:launcher_app/src/controllers/drive_notice.dart';

void main() {
  group('deriveDriveNotice', () {
    // (אוצריא שחררה, עבודה של הכלי אחרי הספרייה) → מה אומרים.
    const table = <(bool, bool), DriveNotice>{
      (false, false): DriveNotice.keep,
      (false, true): DriveNotice.keep,
      (true, true): DriveNotice.keepUntilToolFinishes,
      (true, false): DriveNotice.disconnectNow,
    };
    for (final entry in table.entries) {
      final (released, later) = entry.key;
      test('שחרור=$released, עבודה נוספת=$later → ${entry.value.name}', () {
        expect(
          deriveDriveNotice(
            sourceReleased: released,
            laterWorkReadsDrive: later,
          ),
          entry.value,
        );
      });
    }
  });
}
