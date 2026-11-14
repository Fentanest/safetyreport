// Temporary product compatibility import. Common auth implementation is already
// independent of slice/campaign descriptors; this product registration is removed
// with the product files after import owners integrate the common entry.
library;

export '../../auth/auth_control_adapters.dart';
import '../../auth/auth_control_adapters.dart';
import '../../auth/auth_commit_fence.dart';
import '../../auth/authorized_sql.dart' as sql;
import '../../auth/product_auth_fence.dart';
import '../../diagnostics/runtime_diagnostics.dart';
import '../../consent_catchup.dart';
import 'campaign_activation.dart';
import 'product_slice_units.dart' show SliceProductIo;
import 'slice_wiring.dart';
import '../control/control_executor.dart' show UnitCleanupPending;

/// Lazy ordinary consumer registration, alongside credential bootstrap at each
/// app/Worker entry. No DB open/capture/native permission occurs during setup.
void registerAuthProductConsumers({
  sql.AuthSessionReader? sessionReader,
  CampaignStatusSource? campaignStatusSource,
  SliceProductIo? campaignIo,
}) {
  final reader = sessionReader ?? ProductAuthSessionReader();
  final activation = CampaignActivationPolicy(
    reader: reader,
    source: campaignStatusSource,
  );
  CampaignSliceWiring.activationPolicy = activation;
  CampaignSliceWiring.productIo = campaignIo;
  ConsentCatchup.protocolResolver = activation.protocol;
  ConsentCatchup.directiveProvider = activation.directive;
  ConsentCatchup.authFenceFactory = (store, uuid) =>
      activation.bind(store, ProductAuthFence(store, uuid));
  ConsentCatchup.authSessionReader = reader;
  ConsentCatchup.standaloneAuthEntry = <T>(store, body) async {
    if (AuthExecutionContext.current != null) {
      throw const sql.AuthUnavailable('nested_auth_unit');
    }
    try {
      await AuthProductLifecycle.ensureInstalled();
    } on AuthControlInstallationWait catch (e) {
      // Ordinary standalone work retains the structured owned Pending outcome.
      if (e.cause is UnitCleanupPending) throw e.cause;
      rethrow;
    }
    final producer = AuthCommitFenceBindings.sessionTransitions;
    final units = AuthCommitFenceBindings.businessUnits;
    if (producer is! ControllerSessionTransitions ||
        units is! M1fAuthBusinessUnits) {
      throw const sql.AuthUnavailable('auth_fence_unavailable');
    }
    final bound = producer.controller.fence;
    if (!identical(bound.store.db, store.db)) {
      throw const sql.AuthUnavailable('db_replaced');
    }
    return RuntimeDiagnostics.scope(
      () => units.withNamedUnit<T>('U-M2', bound.dbUuid, body),
      trigger: 'auth_entry',
    );
  };
}
