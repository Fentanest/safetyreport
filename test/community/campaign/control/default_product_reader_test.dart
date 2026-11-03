import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../../catchup/catchup_harness.dart' as m2;
import 'control_harness.dart';
import 'fake_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'default product descriptors use the registered product reader; idle v2 driver still completes',
    () async {
      OwnershipBroker.resetEngineForTest();
      final n = await CH.create();
      final h = await m2.Harness.create();
      addTearDown(() async {
        CampaignSliceWiring.enabled = false;
        CampaignSliceWiring.invoker = null;
        ConsentCatchup.authFenceFactory = null;
        ConsentCatchup.authSessionReader = null;
        await h.dispose();
        await n.dispose();
      });
      await h.bindDbUuid('dbA');
      CampaignSliceWiring.enabled = true;
      CampaignSliceWiring.invoker = FakeNative(n).invoke;
      ConsentCatchup.authFenceFactory = (_, _) => h.fence;
      ConsentCatchup.authSessionReader = h.reader;
      final r = await CampaignSliceWiring.runSliceFromTrigger(h.store, 'probe');
      expect(r?.status.name, 'ran', reason: '$r');
    },
  );
}
