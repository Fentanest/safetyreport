// D178: the retired PC import harness cannot enable conversion through env flags.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';


void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'D178 retired PC import entry refuses without reading input or producing output',
    () async {
      await expectLater(
        LocalDbService.importFromServerDb('/retired-input-must-not-be-read.db'),
        throwsA(isA<BackupInputException>()),
      );
    },
  );
}
