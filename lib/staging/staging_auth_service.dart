import '../services/app_storage_scope.dart';
import '../services/community_auth_service.dart';

/// Staging keeps the production PKCE protocol, guarded by its isolated origin.
/// Production main never imports this module.
class StagingAuthService extends CommunityAuthService {
  StagingAuthService({
    super.config,
    super.client,
    super.storage,
    super.launcher,
    super.now,
  }) {
    if (!isStagingBuild) throw StateError('staging_flavor_required');
    if (config.supabaseUrl != 'https://v3-staging.worklazy.net') {
      throw StateError('staging_origin_required');
    }
  }
}
