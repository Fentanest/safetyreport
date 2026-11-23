import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/community/ownership/send_coordinator.dart';

class _HeldSink extends http.BaseClient {
  final headers = Completer<http.StreamedResponse>();
  int sends = 0;
  CommitPermit? permit;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    sends++;
    permit = OwnershipEgress.debugActivePermit;
    return headers.future;
  }
}

Future<Submission> _submit(_HeldSink sink) async {
  final egress = OwnershipEgress(
    sink: sink,
    origin: 'https://example.invalid',
    publicKey: 'synthetic',
  );
  final packet = FrozenPacket(
    kind: EgressKind.readControl,
    route: 'community-account/status',
    body: const {'protocol': 1},
  );
  final prepared = await egress.prepareAttempt(
    packet,
    current: () async => true,
    token: ({rejected}) async => 'synthetic',
  );
  return egress.submit(packet, prepared);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('unused timed view creates no timeout or unhandled error', (
    tester,
  ) async {
    final sink = _HeldSink();
    final submission = await _submit(sink);
    var actualEnded = false;
    final actual = submission.actualResponse.then((response) {
      actualEnded = true;
      return response;
    });
    expect(sink.permit, isNotNull);
    await tester.pump(const Duration(seconds: 31));
    expect(actualEnded, isFalse);
    expect(tester.takeException(), isNull);
    sink.headers.complete(
      http.StreamedResponse(const Stream<List<int>>.empty(), 200),
    );
    expect((await actual).statusCode, 200);
    expect(sink.sends, 1);
  });
  testWidgets('legacy response times out while original future remains live', (
    tester,
  ) async {
    final sink = _HeldSink();
    final submission = await _submit(sink);
    Object? timedError;
    var actualEnded = false;
    final actual = submission.actualResponse.then((value) {
      actualEnded = true;
      return value;
    });
    final timed = submission.response.then<void>(
      (_) {},
      onError: (Object error, StackTrace _) {
        timedError = error;
      },
    );
    await tester.pump(const Duration(seconds: 31));
    await timed;
    expect(timedError, isA<TimeoutException>());
    expect(
      actualEnded,
      isFalse,
      reason: 'timeout is not actual HTTP completion',
    );
    sink.headers.complete(
      http.StreamedResponse(const Stream<List<int>>.empty(), 200),
    );
    expect((await actual).statusCode, 200);
    expect((await submission.response).statusCode, 200);
    expect(sink.sends, 1, reason: 'reading either future cannot resubmit');
  });
}
