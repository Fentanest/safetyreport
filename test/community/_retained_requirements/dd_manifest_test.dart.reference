// ignore_for_file: avoid_print, empty_catches, unused_import, unused_shown_name, curly_braces_in_flow_control_structures
import '../../support/algorithm_sql_runner.dart';
// M1c campaign 전송 (mock HTTP): 고정·서명·재전송·예산·fence.
// reconcile·certificate(M1d)와 challenge 결합(M1e)은 하지 않는다.
import '../../support/campaign_sql_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/campaign_run_adapter.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart';
import 'package:safetyreport/community/ownership/applied_view.dart' show AppliedPin;
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart'
    show RawSnapshotLoad, RawSnapshotState;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawSnapshot;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/canonical.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;
import 'package:safetyreport/community/v3/run_identity.dart'
    show UploadRunSnapshot;
import 'package:safetyreport/community/v3/wire.dart'
    show p1363FromDer, v3SourceKey;

CampaignRunKey testKey({int generation = 1, String local = 'local-1'}) =>
    CampaignRunKey(
      accountId: '33333333-3333-4333-8333-333333333333',
      datasetKey: 'a' * 64,
      localDatasetId: local,
      generation: generation,
    );

Map<String, Object?> testSession() => {
      'session_id': '55555555-5555-4555-8555-555555555555',
      'key_id': '44444444-4444-4444-8444-444444444444',
      'account_id': '33333333-3333-4333-8333-333333333333',
      'dataset_key': 'a' * 64,
      'connection_id': '55555555-5555-4555-8555-555555555555',
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'consent_epoch': 1,
      'writer_epoch': 7,
    };

Map<String, Object?> liveCtx() => {
      'contributor_fingerprint': 'fp1',
      'connection_id': '55555555-5555-4555-8555-555555555555',
      'writer_epoch': 7,
      'dataset_key': 'a' * 64,
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    };

CampaignStatusInput allowedStatus(int generation) => CampaignStatusInput(
      generation: generation,
      state: 'pending',
      operation: 'collect',
      uploadAllowed: 'allowed',
    );

List<CampaignItem> testItems() => [
      CampaignItem(
        sourceReportKey: 'c' * 64,
        rawSha256: 'd' * 64,
        supplementSha256: 'e' * 64,
        contentRevision: 1,
        state: 'candidate',
        exclusionReason: null,
      ),
      CampaignItem(
        sourceReportKey: 'a' * 64,
        rawSha256: 'd' * 64,
        supplementSha256: 'e' * 64,
        contentRevision: 1,
        state: 'candidate',
        exclusionReason: null,
      ),
      CampaignItem(
        sourceReportKey: 'b' * 64,
        rawSha256: 'd' * 64,
        supplementSha256: 'e' * 64,
        contentRevision: 1,
        state: 'candidate',
        exclusionReason: null,
      ),
    ];

String canonicalOf(Map<String, Object?> body) => canonicalV3(body);

// device 서명 DER 고정 바이트 (단일 서명 계약: DER→P1363).
List<int> fakeDerSign() => [
      0x30,
      68,
      0x02,
      32,
      ...List<int>.generate(32, (i) => i + 1),
      0x02,
      32,
      ...List<int>.generate(32, (i) => 32 - i),
    ];

class FakeCampaignTransport implements CampaignTransport {
  FakeCampaignTransport({this.onManifest, this.onCommit});

  final List<Map<String, Object?>> manifestCalls = [];
  final List<Map<String, Object?>> commitCalls = [];
  FutureOr<Map<String, Object?>> Function(Map<String, Object?> body)?
      onManifest;
  FutureOr<Map<String, Object?>> Function(Map<String, Object?> body)?
      onCommit;

  @override
  Future<Map<String, Object?>> postManifestPage(
      Map<String, Object?> body) async {
    manifestCalls.add(Map<String, Object?>.from(body));
    if (onManifest != null) return onManifest!(body);
    return {
      'protocol': 3,
      'request_id': body['request_id'],
      'campaign_generation': body['campaign_generation'],
      'manifest_version': body['manifest_version'],
      'page': body['page'],
      'page_sha256': body['page_sha256'],
      'stored': true,
      'committed': false,
    };
  }

  @override
  Future<Map<String, Object?>> postCommit(Map<String, Object?> body) async {
    commitCalls.add(Map<String, Object?>.from(body));
    if (onCommit != null) return onCommit!(body);
    return {
      'protocol': 3,
      'request_id': body['request_id'],
      'campaign_generation': body['campaign_generation'],
      'manifest_version': body['manifest_version'],
      'run_id': body['run_id'],
    };
  }
}

void main() {
  late Directory dir;
  late CommunityStore cstore;
  late CampaignStore store;
  late W4CampaignRunIdAdapter adapter;
  late FakeCampaignTransport transport;
  late DateTime now;
  late int seq;
  late String revision;

  CampaignSender sender(
          {CampaignSliceBudget? budget,
          int pageSize = 2,
          int envelopeRequests = 0,
          Future<List<int>> Function(List<int>)? sign,
          Future<RawSnapshotLoad> Function(String)? loadRaw,
          DateTime Function()? clock,
          void Function(List<Map<String, Object?>>)? onEnvelopeChunk,
          Future<bool> Function()? caller}) =>
      CampaignSender(
        writeRunner: algorithmSqlRunner(cstore.db),
        store: store,
        resolver: adapter,
        transport: transport,
        accountControlPin: () async => AppliedPin(revision, 'stamp-$revision'),
        sign: sign ?? (bytes) async => fakeDerSign(),
        callerCurrent: caller,
        envelopeSender: ({
          required List<Map<String, Object?>> inputs,
          required CampaignManifestFix fix,
          required UploadRunSnapshot snapshot,
          required Map<String, int> revisionOverrides,
          required Future<bool> Function() current,
        }) async {
          expect(await current(), isTrue);
          expect(snapshot.runId, isNotEmpty);
          onEnvelopeChunk?.call(inputs);
          return {
            'sent': inputs.length,
            'acked': inputs.length,
            'waiting': 0,
            'published': 0,
            'not_public': 0,
            'blocked': 0,
            'requests': envelopeRequests,
          };
        },
        sessionOwner: () async => '33333333-3333-4333-8333-333333333333',
        sequenceAllocator: () async => ++seq,
        loadRaw: loadRaw,
        budget: budget ?? const CampaignSliceBudget(),
        pageSize: pageSize,
        clock: clock,
      );

  setUp(() async {
    sqfliteFfiInit();
    now = DateTime.now().toUtc();
    seq = 100;
    revision = '9';
    dir = await Directory.systemTemp.createTemp('campaign-sender-');
    cstore = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
        path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    await cstore.setContext(liveCtx());
    await cstore.setMeta('local_dataset_id', 'local-1');
    store = campaignSqlFixture(cstore.db);
    await store.init();
    adapter = W4CampaignRunIdAdapter(
      store: cstore,
      owner: '33333333-3333-4333-8333-333333333333',
      sessionOwner: () async => '33333333-3333-4333-8333-333333333333',
      sessionLoginEpoch: () async => 'e1',
    );
    transport = FakeCampaignTransport();
  });

  tearDown(() async {
    await CommunityStore.closeForTest(cstore.path);
    await dir.delete(recursive: true);
  });

  Future<CampaignSendResult> runSend({
    CampaignSliceBudget? budget,
    int pageSize = 2,
    List<CampaignItem> Function()? items,
    Map<String, Object?>? ad = const {'ingest': {'contracts': [3]}},
    bool staging = false,
    CampaignStatusInput? status,
    Future<void> Function()? onFixed,
    DateTime? at,
    Map<String, Object?>? session,
    int envelopeRequests = 0,
    Future<List<int>> Function(List<int>)? sign,
    Future<RawSnapshotLoad> Function(String)? loadRaw,
    Future<String?> Function()? loginEpoch,
    DateTime Function()? clock,
    void Function(List<Map<String, Object?>>)? onEnvelopeChunk,
    Future<bool> Function()? caller,
  }) =>
      sender(
              budget: budget,
              pageSize: pageSize,
              envelopeRequests: envelopeRequests,
              sign: sign,
              loadRaw: loadRaw,
              clock: clock,
              onEnvelopeChunk: onEnvelopeChunk,
              caller: caller)
          .send(
        key: testKey(),
        owner: '33333333-3333-4333-8333-333333333333',
        status: status ?? allowedStatus(1),
        liveAdvertisement: ad,
        isStaging: staging,
        sessionScope: session ?? testSession(),
        listItems: items ?? testItems,
        now: at ?? now,
        onSnapshotFixedForTest: onFixed,
        sessionLoginEpoch: loginEpoch,
      );

  // EM-P2-D: the SERVER refusal and the LOCAL final-boundary rebuild refusal
  // (nothing was sent) both end in a new transport for the changed body.
  for(final code in ['ownership_refresh_required','ownership_rebuild_required'])
  for(final route in ['manifest','commit']) {
    test('ACR $route $code must allocate a new request id and sequence', ()async{
      var calls=0;
      Map<String,Object?> ack(Map<String,Object?> b)=> route=='manifest'?{'protocol':3,'request_id':b['request_id'],'campaign_generation':b['campaign_generation'],'manifest_version':b['manifest_version'],'page':b['page'],'page_sha256':b['page_sha256'],'stored':true,'committed':false}:{'protocol':3,'request_id':b['request_id'],'campaign_generation':b['campaign_generation'],'manifest_version':b['manifest_version'],'run_id':b['run_id']};
      Future<Map<String,Object?>> send(Map<String,Object?> b)async{
        calls++;if(calls==1)throw V3Failure(code,retryable:code=='ownership_rebuild_required',queueHold:code=='ownership_refresh_required',httpStatus:code=='ownership_refresh_required'?403:null);
        return ack(b);
      }
      if(route=='manifest'){transport.onManifest=send;}else{transport.onCommit=send;}
      final first=await runSend();
      expect(first.committed,isFalse);
      final old=(route=='manifest'?transport.manifestCalls:transport.commitCalls).first;
      revision='12';
      final second=await runSend(at:now.add(const Duration(hours:1)));
      final newer=(route=='manifest'?transport.manifestCalls:transport.commitCalls)[1];
      print('ACR $route: ${old['account_control_revision']}->${newer['account_control_revision']} id ${old['request_id']}->${newer['request_id']} sequence ${old['sequence']}->${newer['sequence']}; committed=${second.committed}');
      File('/dev/null').writeAsStringSync(jsonEncode([old,newer]));
      expect(newer['request_id'],isNot(old['request_id']),reason:'D90 requires a new transport request when the signed body/ACR changes');
      expect(newer['sequence'],isNot(old['sequence']));
    });
  }
}
