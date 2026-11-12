import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:safetyreport/services/app_storage_scope.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'actual iOS keychain session lifecycle uses device-only storage',
    (_) async {
      await verifyIosKeychainLifecycle();
    },
  );
}

Future<void> verifyIosKeychainLifecycle() async {
  void equal(Object? actual, Object? expected) {
    if (actual != expected) {
      throw StateError('keychain fixture value mismatch');
    }
  }

  const storage = FlutterSecureStorage(iOptions: appIosSecureStorageOptions);
  const key = 'ios_s2_synthetic_session_test';
  try {
    await storage.write(key: key, value: 'synthetic-account-a');
    equal(await storage.read(key: key), 'synthetic-account-a');
    await storage.write(key: key, value: 'synthetic-account-a-refreshed');
    equal(await storage.read(key: key), 'synthetic-account-a-refreshed');
    await storage.delete(key: key);
    equal(await storage.read(key: key), null);
    await storage.write(key: key, value: 'synthetic-account-b');
    equal(await storage.read(key: key), 'synthetic-account-b');
  } finally {
    await storage.delete(key: key);
  }
  equal(await storage.read(key: key), null);
}
