// ignore_for_file: avoid_print, empty_catches, unused_import, unused_local_variable, prefer_interpolation_to_compose_strings
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:safetyreport/community/v3/canonical.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:http/testing.dart';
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
  late ChallengeJob fresh;
  late String rid;
  setUp(()async {
    f=AuthorizedSqlFixture();await f.open();
    await f.base.store.db.update('auth_authority',{'owner_id':data.account},where:'id=1');
    f.base.session=const core.ExternalAuthSession(ownerId:data.account,loginInstance:'A-1',usable:true);
    await f.base.store.setContext({...data.liveContext(),'contributor_fingerprint':'fp'});
    f.scope.addAll({'dataset':data.dataset,'connection':data.connection,'grant':data.grant,'epoch':7});
    final q=ChallengeStore(f.base.store.db,v3StateScope(owner:data.account,dataset:data.dataset,local:f.scope['local'] as String));
    await ChallengeStore.initialize(q.ex);await q.enqueueFromAck(uploadRequestId:'fixture',ack:{'challenge':data.challengeJson()},now:data.t0);
    // Leave the new row unclaimed: the actual worker allocates its first ID.
  });
  tearDown(()=>f.close());
  test('a 401-submitted received body is not demoted after the next fence refusal',()async {
    final task=f.prepare<void>('received-401-fence',(unit)async {
      final gate=OwnershipUploadGate.forCurrentUnit()!;
      await gate.acceptSnapshot(OwnershipSnapshot('1',c.allowedCtl('9'),const [],const []));
      var now=data.t0,tokens=0,acquires=0;
      final wire=<Map<String,Object?>>[];
      final scope=v3StateScope(owner:data.account,dataset:data.dataset,local:f.scope['local'] as String);
      final q=ChallengeStore(f.base.store.db,scope);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(NativePublicationBackend.channel,(call)async {
        if(call.method=='ownershipPublicationAcquire'){acquires++;return acquires==1;}
        return null;
      });
      PublicationFence.backend=const NativePublicationBackend();
      PublicationFence.waitLimit=const Duration(milliseconds:15);
      final transport=ChallengeHttpTransport(origin:'https://retry.invalid',publicKey:'p',client:MockClient((r)async {
        if(r.url.path.endsWith('/ownership-status'))return http.Response(jsonEncode(c.page(account:c.allowedCtl('12'))),200);
        final b=(jsonDecode(r.body) as Map).cast<String,Object?>();wire.add(b);
        if(wire.length==1)return http.Response(jsonEncode({'error':{'code':'auth_required'}}),401);
        if(b['account_control_revision']!='12')return http.Response(jsonEncode({'error':{'code':'ownership_refresh_required'},'account_upload':c.allowedCtl('12')}),403);
        return http.Response(jsonEncode({'protocol':3,'challenge_id':data.challengeId,'received_at':data.t0.toIso8601String(),'finalized':false,'outcome':null}),200);
      }),identity:()async=>(owner:data.account,loginEpoch:'A-1'),token:({rejected})async=>'synthetic-${++tokens}',clock:()=>now);
      final worker=ChallengeQueueWorker(store:q,writeRunner:unit.write,transport:transport,owner:'actual-worker',clock:()=>now,currentAccount:()async=>data.account,fence:()async=>true);
      try {
        await worker.runDue();
        expect(wire,hasLength(1));
        final first=(await q.get(data.challengeId))!;
        final after401=await gate.receivedPin(first.receivedRequestId!);
        PublicationFence.backend=null;
        await gate.acceptSnapshot(OwnershipSnapshot('1',c.allowedCtl('12'),const [],const []));
        for(var n=0;n<2;n++){now=now.add(const Duration(minutes:5));await worker.runDue();}
        print('RECEIVED_401_FENCE firstError=${first.lastError} unpreparedAfter401=${after401?.unprepared} wire='+jsonEncode(wire));
        final byId=<String,String>{};
        for(final b in wire){
          final id=b['request_id'] as String,digest=canonicalV3(b);
          if(byId.containsKey(id))expect(digest,byId[id],reason:'a request that reached the raw sink (including 401) must keep its original body');
          byId[id]=digest;
        }
        expect((await q.get(data.challengeId))!.state,ChallengeQueueState.responsePending);
      }finally {
        PublicationFence.backend=null;PublicationFence.waitLimit=const Duration(seconds:30);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(NativePublicationBackend.channel,null);
      }
    });
    await task.prepared;task.start();await task.actual;
  });
}
