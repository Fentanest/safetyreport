// D240 ticket purpose: actual Dart transport (issue args, ct2 core/handle
// digest checks) against the Kotlin ledger at SR_CONTROL_V2_HOST. The host
// must accept optlink-4.8+ issue args; a host whose generated native schema
// predates D240 answers Invalid at issue, which this test reports as a failure.
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../../support/auth_product_host_fixture.dart';

Map<String, Object?> _core(Map ticket) {
  final parts = (ticket['intentTicket'] as String).split('.');
  return (jsonDecode(
            utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
          )
          as Map)
      .cast<String, Object?>();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthProductHostFixture native;
  final tickets = <String, Map>{};
  setUp(() async {
    tickets.clear();
    native = await AuthProductHostFixture.createUnbound();
  });
  tearDown(() => native.dispose());

  CampaignControlClient client({
    Map<String, Object?> Function(Map<String, Object?>)? issued,
  }) => CampaignControlClient(
    (method, args) async {
      final reply = await native.invoke(method, args);
      if (method == 'issueIntentTicket' && reply != null) {
        final value = Map<String, Object?>.from(reply);
        tickets[args['intentNonce'] as String] = Map.of(value['ticket'] as Map);
        return issued == null ? value : issued(value);
      }
      return reply;
    },
    newRequestId: controlV2NewNonce,
    broker: OwnershipBroker(),
  );

  test(
    'bootstrap-labelled begin/verify run end to end; native signs purpose',
    () async {
      final control = client();
      // One gateway consumer owns begin and its verification (as in
      // AuthControlBootstrap); native binds the capability to it.
      final consumer = controlV2NewNonce();
      String? capability;
      final begin = control.requestBootstrap(
        method: 'beginBootstrap',
        payload: {},
        consumerOwner: consumer,
        consume: (_, reply) {
          capability = reply.data['capability'] as String?;
          return ControlConsumption.bootstrapOwned;
        },
      );
      expect(begin.purpose, ControlIntentPurpose.bootstrap);
      final granted = await control.execute(begin);
      expect(granted.code, 'Granted');
      final ticket = tickets[begin.nonce]!;
      expect(ticket['purpose'], 'bootstrap');
      expect(_core(ticket)['purpose'], 'bootstrap');
      final verify = control.requestBootstrap(
        method: 'bootstrapDbVerified',
        payload: {
          'capability': capability,
          'dbUuid': AuthProductHostFixture.dbUuid,
        },
        consumerOwner: consumer,
        consume: (_, _) => ControlConsumption.cleanupConfirmed,
      );
      expect((await control.execute(verify)).code, 'Ready');
      expect(_core(tickets[verify.nonce]!)['purpose'], 'bootstrap');
    },
  );

  test(
    'unlabelled request stays UNKNOWN with the old canonical core',
    () async {
      final control = client();
      final begin = control.request(
        method: 'beginBootstrap',
        payload: {},
        consumerOwner: controlV2NewNonce(),
        consume: (_, _) => ControlConsumption.bootstrapOwned,
      );
      expect(begin.purpose, ControlIntentPurpose.unknown);
      expect((await control.execute(begin)).code, 'Granted');
      final ticket = tickets[begin.nonce]!;
      expect(ticket.containsKey('purpose'), false);
      expect(
        _core(ticket).keys.toSet(),
        ((ControlV2Contract.instance.schema['x-rules']
                    as Map)['ticketSigningTuple']
                as List)
            .toSet(),
      );
    },
  );

  for (final (name, forge) in [
    (
      'native drops the requested label',
      (Map<String, Object?> v) => {
        ...v,
        'ticket': {...(v['ticket'] as Map)}..remove('purpose'),
      },
    ),
  ]) {
    test('$name: Dart refuses the ticket before staging', () async {
      final control = client(issued: forge);
      final begin = control.requestBootstrap(
        method: 'beginBootstrap',
        payload: {},
        consumerOwner: controlV2NewNonce(),
        consume: (_, _) => ControlConsumption.bootstrapOwned,
      );
      await expectLater(
        control.execute(begin),
        throwsA(
          isA<ControlError>().having((e) => e.code, 'code', 'ProtocolUnknown'),
        ),
      );
      expect(
        (await native.host.command({'op': 'counts'}))['request_stream'],
        isNot(greaterThan(1)),
      );
    });
  }

  test(
    'native adds a label nobody requested: Dart refuses the ticket',
    () async {
      final control = client(
        issued: (v) => {
          ...v,
          'ticket': {...(v['ticket'] as Map), 'purpose': 'bootstrap'},
        },
      );
      final begin = control.request(
        method: 'beginBootstrap',
        payload: {},
        consumerOwner: controlV2NewNonce(),
        consume: (_, _) => ControlConsumption.bootstrapOwned,
      );
      await expectLater(
        control.execute(begin),
        throwsA(
          isA<ControlError>().having((e) => e.code, 'code', 'ProtocolUnknown'),
        ),
      );
    },
  );

  test('native refuses a non-bootstrap stage on a labelled ticket', () async {
    final control = client();
    final status = await control.transport.status();
    final issued = await native.host.invoke('issueIntentTicket', {
      'protocol': 2,
      for (final k in [
        'ledgerEpoch',
        'processEpoch',
        'rootId',
        'producerCapability',
      ])
        k: status[k],
      'producer': 'dartRoot',
      'intentOrdinal': (status['nextIntentOrdinal'] as Map)['work'],
      'intentNonce': controlV2NewNonce(),
      'consumerOwner': controlV2NewNonce(),
      'lane': 'work',
      'purpose': 'bootstrap',
    });
    final staged = await native.host.invoke('stageRequest', {
      'ticket': issued!['ticket'],
      'expectedNext':
          ((status['lanes'] as Map)['work'] as Map)['nextSeq'] as int,
      'command': {
        'businessMethod': 'heartbeat',
        'payload': {'handle': controlV2NewNonce()},
      },
    });
    // ENGINE-ORPHAN 5.1: InvalidTransition with no sequence/head.
    expect(staged!['code'], 'InvalidTransition');
    final lane = await native.host.invoke('laneSnapshot', {
      'protocol': 2,
      for (final k in ['ledgerEpoch', 'processEpoch', 'rootId']) k: status[k],
      'lane': 'work',
    });
    expect((lane!['state'] as Map)['headState'], 'empty');
    expect(
      (lane['state'] as Map)['nextSeq'],
      ((status['lanes'] as Map)['work'] as Map)['nextSeq'],
      reason: 'no sequence consumed by the refused stage',
    );
  });
}
