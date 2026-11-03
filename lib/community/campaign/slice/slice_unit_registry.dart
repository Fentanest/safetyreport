// D71 product composition. Registration constructs descriptors only; the
// prepared unit owns every subsequent read, SQL stage, HTTP and cleanup.
library;

import '../campaign_store.dart';
import '../../auth/authorized_sql.dart' show UnitSqlRunner, AuthSessionReader;
import '../reconcile_gc.dart';
import '../reconcile_gc_receipts.dart';
import '../reconcile_model.dart';
import '../../challenge/challenge_gc_gate.dart';
import 'slice_runner.dart';
import 'slice_units.dart';
import 'product_slice_units.dart';
import '../../community_store.dart';
import '../../upload_pause.dart';
import '../../v3/app_runtime.dart' show issueCampaignSliceSession;

/// Five owner implementations, registered without invoking their I/O or gates.
/// U-M2 remains the existing first entry in CampaignSliceWiring.defaultUnits.
class SliceUnitRegistry {
  SliceUnitRegistry({
    required this.normal,
    required this.reconcile,
    required this.received,
    required this.local,
    required this.gc,
    required this.isUploadPaused,
  }) {
    final supplied = [normal, reconcile, received, local, gc];
    for (var i = 0; i < supplied.length; i++) {
      if (supplied[i].name != names[i]) {
        throw ArgumentError.value(supplied[i].name, names[i], 'unit_name');
      }
    }
  }

  factory SliceUnitRegistry.product(
    CommunityStore store, {
    SliceProductIo? io,
    AuthSessionReader? sessionReader,
    Future<bool> Function()? verify,
  }) {
    final external =
        io ??
        SliceProductIo(
          sessionReader: sessionReader,
          issueSession: issueCampaignSliceSession,
        );
    ProductSliceUnit unit(String name) =>
        ProductSliceUnit(name, store, external, verify ?? () async => true);
    // Admission consumes the deletion tx supplied by the actual uploader;
    // constructing this read-only quota service opens/writes nothing.
    installQuarantineQuotaAdmission(
      ReconcileGc.readOnly(store: CampaignStore(store.db)),
    );
    return SliceUnitRegistry(
      normal: unit('U-N'),
      reconcile: unit('U-R'),
      received: unit('U-C.recv'),
      local: unit('U-C.local'),
      gc: unit('U-G'),
      isUploadPaused: () => UploadPause.isPaused(store),
    );
  }

  static const names = ['U-N', 'U-R', 'U-C.recv', 'U-C.local', 'U-G'];
  final SliceUnit normal, reconcile, received, local, gc;
  final Future<bool> Function() isUploadPaused;

  /// Only network units consume networkAllowed. UploadPause blocks U-R body
  /// and due, while local recovery and GC remain independently reachable.
  List<SliceUnit> units() => List.unmodifiable([
    NetworkGatedUnit(normal),
    NetworkGatedUnit(UploadPauseGate(reconcile, isUploadPaused)),
    NetworkGatedUnit(received),
    local,
    gc,
  ]);

  /// D7 is an additional deletion condition, never a replacement for GC's
  /// original proof/retention/reference/authorization checks. No disabled or
  /// missing-provider policy can be selected through the product composition.
  static ReconcileGc collector({
    required CampaignStore store,
    required UnitSqlRunner writeRunner,
    required ReconcileUnitGuard guard,
    GcNormalEvidence? normalEvidence,
    DateTime Function()? clock,
  }) => ReconcileGc(
    store: store,
    writeRunner: writeRunner,
    executionGuard: guard,
    normalEvidence: normalEvidence ?? const V3ReceiptGcEvidence(),
    clock: clock,
    chdispGate: m1eChdispGateForGc,
    challengePolicy: GcChallengePolicy.requireDisposition,
  );
}
