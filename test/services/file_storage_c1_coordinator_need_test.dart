import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'C1 necessity witness: old file exclusion does not exclude another isolate',
    () async {
      var parentStillHeld = false;
      await LocalDbService.withFileExclusiveForTest(() async {
        parentStillHeld = true;
        final childEntered = await Isolate.run(
          () => LocalDbService.withFileExclusiveForTest(() async => true),
        );
        // This witnesses the limitation of the still-unmigrated production guard,
        // not a claim that C1 already protects production SQLite connections.
        expect(childEntered, isTrue);
        expect(parentStillHeld, isTrue);
      });
      parentStillHeld = false;
    },
  );
}
