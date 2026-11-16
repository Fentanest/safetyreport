// Separate staging entry. Production main never imports this module or its UI.
import 'package:flutter/material.dart';
import 'main.dart' as production;
import 'community/campaign/slice/auth_product_adapters.dart'
    show registerM1fAuthProduct;
import 'community/upload/upload_background.dart'
    show openCommunityStoreForBackground;
import 'community/community_store.dart';
import 'services/app_storage_scope.dart';
import 'services/community_auth_service.dart';
import 'services/secure_storage_migration.dart';
import 'services/bundled_sqlite.dart';
import 'staging/staging_auth_service.dart';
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

/// Same lazy auth installation registration as app/Worker, before staging login.
/// Optional opener permits host verification against an isolated canonical DB.
void registerStagingAuthProduct({
  Future<CommunityStore?> Function()? openStore,
}) {
  if (!isStagingBuild) throw StateError('staging_flavor_required');
  // 제품 진입(main.dart·백그라운드·알림)과 같은 등록 하나. 캠페인 소비자 등록은
  // 폐지됐다(aec58c30) — 진입은 공통 어댑터를 직접 쓴다.
  registerM1fAuthProduct(
    openStore: openStore ?? openCommunityStoreForBackground,
  );
}

@pragma('vm:entry-point')
Future<void> communityBackgroundMain() async {
  _configure();
  registerStagingAuthProduct();
  await production.communityBackgroundMain();
}

@pragma('vm:entry-point')
Future<void> notificationBackgroundMain() async {
  _configure();
  registerStagingAuthProduct();
  await production.notificationBackgroundMain();
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _configure();
  registerStagingAuthProduct();
  final readiness = await SecureStorageMigration.checkReady();
  if (readiness != SecureStorageReadiness.ready) {
    runApp(SecureStorageRecoveryApp(readiness: readiness, onRecovered: main));
    return;
  }
  await BundledSqlite.initialize();
  final auth = CommunityAuthService.instance as StagingAuthService;
  await auth.load();
  await enterStagingApp(openStore: CommunityStore.open);
}

/// Seed before entering the shared app, including when no Kakao session exists.
/// The shared app owns cold/warm callback delivery and candidate confirmation.
/// [appMain] lets host tests observe the real F05 seed at the handoff boundary.
/// [openStore] is the community store open the seed uses (the app passes [CommunityStore.open]).
Future<void> enterStagingApp({
  required Future<CommunityStore> Function() openStore,
  Future<void> Function()? appMain,
}) async {
  if (!isStagingBuild) throw StateError('staging_flavor_required');
  await seedStagingFixture(openStore: openStore);
  await (appMain ?? production.main)();
}
