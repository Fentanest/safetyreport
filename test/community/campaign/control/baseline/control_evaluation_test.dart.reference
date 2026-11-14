import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_evaluation.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';

import '../../../support/control_v2_test_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2TestNative native;
  late ControlEvaluationRequester source;
  setUp(() {
    OwnershipBroker.resetEngineForTest();
    native = ControlV2TestNative();
    source = ControlEvaluationRequester(
      ControlV2Transport(native.invoke, newNonce: native.nonce),
    );
  });
  tearDown(() {
    CampaignSliceWiring.enabled = false;
    CampaignSliceWiring.invoker = null;
  });

  test(
    'source enqueues v2 evaluation against native bound DB without event UUID',
    () async {
      await source.request();
      expect(native.evaluations, 1);
      expect(
        native.calls,
        containsAllInOrder([
          'issueIntentTicket',
          'stageRequest',
          'executeRequest',
          'consumeRequest',
          'ackRequest',
        ]),
      );
      expect(native.calls, isNot(contains('requestEvaluation')));
      expect(native.receipts, isEmpty);
    },
  );

  for (final method in ['stageRequest', 'executeRequest', 'ackRequest']) {
    test(
      'source retries original typed intent after lost $method reply',
      () async {
        native.dropReply = method;
        await expectLater(source.request(), throwsStateError);
        await source.request();
        expect(native.evaluations, 1);
        expect(native.ordinals['work'], 2);
        expect(native.accepted['work'], 1);
        expect(native.calls.where((m) => m == 'stageRequest'), hasLength(1));
      },
    );
  }

  test(
    'same outstanding source joins; subsequent new wake gets new intent',
    () async {
      final first = source.request();
      expect(identical(first, source.request()), isTrue);
      await first;
      expect(native.evaluations, 1);
      await source.request();
      expect(native.evaluations, 2);
    },
  );

  test(
    'unbound native scope never opens business DB or requests mutation',
    () async {
      native.boundDbUuid = null;
      await source.request();
      expect(native.calls, ['status']);
      expect(native.evaluations, 0);
    },
  );

  test('product legacy wake wiring uses the engine-shared v2 source', () async {
    CampaignSliceWiring.enabled = true;
    CampaignSliceWiring.invoker = native.invoke;
    native.dropReply = 'executeRequest';
    await expectLater(
      CampaignSliceWiring.requestEvaluationOnly(),
      throwsStateError,
    );
    await CampaignSliceWiring.requestEvaluationOnly();
    expect(native.evaluations, 1);
    expect(native.calls, isNot(contains('requestEvaluation')));
    expect(native.receipts, isEmpty);
  });
}
