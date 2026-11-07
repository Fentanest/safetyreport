// ignore_for_file: avoid_print, empty_catches, unused_import, unused_local_variable
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:http/testing.dart';
import 'package:flutter/services.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/challenge/challenge_http.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/upload/community_ingest_client.dart';
import '../../support/authorized_sql_fixture.dart';
import '../challenge/m1e_support.dart' as data;
import './common_status_test.dart' as c;
import './support_summary_test.dart' show blocked;
import '../v3/upload_test.dart' as u;

class PermitSpy extends http.BaseClient {
  PermitSpy(this.receive);
  final Map<String,Object?> Function(http.BaseRequest) receive;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest r) {
    expect(OwnershipEgress.debugActivePermit,isNotNull,reason:'actual adapter raw sink entered without a permit');
    return Future.value(http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(receive(r)))),200));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthorizedSqlFixture f;
  setUp(()async {
    f=AuthorizedSqlFixture();await f.open();
    await f.base.store.db.update('auth_authority',{'owner_id':data.account},where:'id=1');
    f.base.session=const core.ExternalAuthSession(ownerId:data.account,loginInstance:'A-1',usable:true);
    await f.base.store.setContext({...data.liveContext(),'contributor_fingerprint':'fp'});
    f.scope.addAll({'dataset':data.dataset,'connection':data.connection,'grant':data.grant,'epoch':7});
    final q=ChallengeStore(f.base.store.db,v3StateScope(owner:data.account,dataset:data.dataset,local:f.scope['local'] as String));
    await ChallengeStore.initialize(q.ex);await q.enqueueFromAck(uploadRequestId:'fixture',ack:{'challenge':data.challengeJson()},now:data.t0);
    // The row stays unclaimed: the real worker allocates the first request ID.
  });
  tearDown(()async{
    PublicationFence.backend=null;CloudAvailability.shared=null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(NativePublicationBackend.channel,null);
    await f.close();
  });

  // 455-P2-B audit: EVERY first-preparation failure of a NEW received request
  // (token, signed-in identity, ownership hold, native fence, cloud admission,
  // snapshot) leaves a request that recovers with ONE received and the same ID
  // once the condition clears. Nothing was built or sent, so none may turn
  // into a permanent `received_wire_unproven`.
  for(final kind in ['token','identity','blocked','fence','cloud','snapshot']) {
    test('new received ID recovers after a first preparation failure: $kind',()async {
      final task=f.prepare<void>('em4-$kind',(unit)async {
        var now=data.t0,raw=0;var broken=true;String? sentAcr;
        final gate=OwnershipUploadGate.forCurrentUnit()!;
        if(kind!='snapshot')await gate.acceptSnapshot(OwnershipSnapshot('1',c.allowedCtl(kind=='blocked'?'3':'9'),const [],const []));
        if(kind=='blocked')await gate.accept({'account_upload':blocked()},OwnershipControlSource.status);
        if(kind=='fence'){PublicationFence.backend=const NativePublicationBackend();} // no channel => fail closed
        if(kind=='cloud'){final cloud=CloudAvailability(f.base.store,'https://retry.invalid',now:()=>now);CloudAvailability.shared=cloud;await cloud.failed(statusCode: 503);}
        final q=ChallengeStore(f.base.store.db,v3StateScope(owner:data.account,dataset:data.dataset,local:f.scope['local'] as String));
        final transport=ChallengeHttpTransport(origin:'https://retry.invalid',publicKey:'p',client:MockClient((r)async {
          if(r.url.path.endsWith('/ownership-status')){
            if(kind=='snapshot'&&broken)return http.Response(jsonEncode({'error':{'code':'server_unavailable','retryable':true}}),503);
            return http.Response(jsonEncode(c.page(account:c.allowedCtl('12'))),200);
          }
          raw++;sentAcr=(jsonDecode(r.body) as Map)['account_control_revision'] as String?;return http.Response(jsonEncode({'protocol':3,'challenge_id':data.challengeId,'received_at':data.t0.toIso8601String(),'finalized':false,'outcome':null}),200);
        }),
          identity:()async=>kind=='identity'&&broken?null:(owner:data.account,loginEpoch:'A-1'),
          token:({rejected})async=>kind=='token'&&broken?null:'synthetic',clock:()=>now);
        final worker=ChallengeQueueWorker(store:q,writeRunner:unit.write,transport:transport,owner:'actual-worker',clock:()=>now,currentAccount:()async=>data.account,fence:()async=>true);
        await worker.runDue();
        final first=(await q.get(data.challengeId))!;
        expect(raw,0,reason:'nothing may be sent while the preparation is broken');
        expect(first.receivedRequestId,isNotNull);
        // the condition clears
        broken=false;
        if(kind=='blocked')expect(await gate.acceptSnapshot(OwnershipSnapshot('2',c.allowedCtl('12'),const [],const [])),isTrue);
        if(kind=='fence'){TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(NativePublicationBackend.channel,(call)async=>true);
          // the applied view moved while the fence was unavailable: the never-sent request must be built from the NEW view
          expect(await gate.acceptSnapshot(OwnershipSnapshot('2',c.allowedCtl('12'),const [],const [])),isTrue);}
        if(kind=='snapshot')await gate.acceptSnapshot(OwnershipSnapshot('1',c.allowedCtl('12'),const [],const []));
        now=now.add(Duration(minutes:kind=='cloud'?40:10));
        await worker.runDue();
        final after=(await q.get(data.challengeId))!;
        print('EM4 kind=$kind raw=$raw state=${after.state} firstId=${first.receivedRequestId} afterId=${after.receivedRequestId} firstError=${first.lastError} afterError=${after.lastError}');
        expect(raw,1,reason:'a new request that was never built nor sent must be recoverable ($kind)');
        expect(after.receivedRequestId,first.receivedRequestId);
        if(kind=='fence')expect(sentAcr,'12',reason:'a body pin from a refused-before-submit attempt is not replayed');
      });
      await task.prepared;task.start();await task.actual;
    });
  }
}
