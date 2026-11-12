import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:safetyreport/services/app_storage_scope.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'actual iOS keychain session lifecycle uses device-only storage',
    (_) async {
      const storage = FlutterSecureStorage(
        iOptions: appIosSecureStorageOptions,
      );
      const key = 'ios_s2_synthetic_session_test';
      try {
        await storage.write(key: key, value: 'synthetic-account-a');
        expect(await storage.read(key: key), 'synthetic-account-a');
        await storage.write(key: key, value: 'synthetic-account-a-refreshed');
        expect(await storage.read(key: key), 'synthetic-account-a-refreshed');
        await storage.delete(key: key);
        expect(await storage.read(key: key), isNull);
        await storage.write(key: key, value: 'synthetic-account-b');
        expect(await storage.read(key: key), 'synthetic-account-b');
      } finally {
        await storage.delete(key: key);
      }
      expect(await storage.read(key: key), isNull);
    },
  );
}
