// EM-P2-D: a LOCAL final-boundary rebuild refusal (nothing was sent) must end
// the open reconcile K as a NEW request (new request id / bytes), exactly like
// a server ownership_refresh_required — never an exact resend of stale bytes.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;

import 'reconcile_test_support.dart';

void main() {
  late Harness h;
  late CampaignManifestFix fix;
  final items = [item(1), item(2)];
  setUp(() async {
    h = await Harness.create();
    fix = await h.start(items: items);
  });
  tearDown(() => h.dispose());

  for (final code in ['ownership_refresh_required', 'ownership_rebuild_required']) {
    test('$code: the open K is abandoned and the next step is a NEW request', () async {
      var n = 0;
      h.transport.handler = (b) async {
        n++;
        if (n == 1) {
          throw V3Failure(code, retryable: true);
        }
        return h.accountComplete(fix, device: h.deviceComplete(fix, items));
      };
      final r1 = await h.step();
      expect(r1, isA<StepWait>());
      expect((r1 as StepWait).reason, code);
      h.clock = h.clock.add(const Duration(minutes: 6));
      final r2 = await h.step();
      expect(r2, isA<StepSettled>());
      expect(h.transport.bodies.length, 2);
      expect(h.transport.bodies[1]['request_id'], isNot(h.transport.bodies[0]['request_id']),
          reason: 'stale-ACR bytes are never resent');
    });
  }
}
