// Separate staging entry. Production main never imports this module or its UI.
import 'package:flutter/material.dart';
import 'main.dart' as production;
import 'services/app_storage_scope.dart';
import 'services/community_auth_service.dart';
import 'services/secure_storage_migration.dart';
import 'services/bundled_sqlite.dart';
import 'staging/staging_auth_service.dart';
import 'staging/staging_login_screen.dart';
import 'staging/seed_fixture.dart';
import 'screens/secure_storage_recovery_screen.dart';

void _configure() {
  if (!isStagingBuild) throw StateError('staging_flavor_required');
  final existing = CommunityAuthService.configuredProvider;
  if (existing == null) {
    CommunityAuthService.configureProvider(StagingAuthService());
  } else if (existing is! StagingAuthService) {
    throw StateError('staging_auth_provider_required');
  }
}

@pragma('vm:entry-point')
Future<void> communityBackgroundMain() async {
  _configure();
  await production.communityBackgroundMain();
}

@pragma('vm:entry-point')
Future<void> notificationBackgroundMain() async {
  _configure();
  await production.notificationBackgroundMain();
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _configure();
  final readiness = await SecureStorageMigration.checkReady();
  if (readiness != SecureStorageReadiness.ready) {
    runApp(SecureStorageRecoveryApp(readiness: readiness, onRecovered: main));
    return;
  }
  await BundledSqlite.initialize();
  final auth = CommunityAuthService.instance as StagingAuthService;
  await auth.load();
  Future<void> enter() async {
    await seedStagingFixture();
    await production.main();
  }

  if (auth.state.value.phase == CommunityAccountPhase.connected) {
    await enter();
    return;
  }
  runApp(
    MaterialApp(
      home: StagingLoginScreen(auth: auth, onConnected: enter),
    ),
  );
}
