// ignore_for_file: avoid_print, empty_catches, unused_import, unused_local_variable
import 'dart:async';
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
  test('fresh received retry recovers after a cold snapshot failure',()async {
    final task=f.prepare<void>('cold-received-retry',(unit)async {
      var now=data.t0,snapshots=0,raw=0;
      final gate=OwnershipUploadGate.forCurrentUnit()!;
      final scope=v3StateScope(owner:data.account,dataset:data.dataset,local:f.scope['local'] as String);
      final q=ChallengeStore(f.base.store.db,scope);
      final transport=ChallengeHttpTransport(origin:'https://retry.invalid',publicKey:'p',client:MockClient((r)async {
        if(r.url.path.endsWith('/ownership-status')){snapshots++;return http.Response(jsonEncode({'error':{'code':'server_unavailable','retryable':true}}),503);}
        raw++;return http.Response(jsonEncode({'protocol':3,'challenge_id':data.challengeId,'received_at':data.t0.toIso8601String(),'finalized':false,'outcome':null}),200);
      }),identity:()async=>(owner:data.account,loginEpoch:'A-1'),token:({rejected})async=>'synthetic',clock:()=>now);
      final worker=ChallengeQueueWorker(store:q,writeRunner:unit.write,transport:transport,owner:'actual-worker',clock:()=>now,currentAccount:()async=>data.account,fence:()async=>true);
      await worker.runDue();
      final first=(await q.get(data.challengeId))!;
      expect(snapshots,1);expect(raw,0);expect(first.receivedRequestId,isNotNull);final pin0=await gate.receivedPin(first.receivedRequestId!);expect(pin0==null||pin0.unprepared,isTrue,reason:'no BODY pin: at most the durable unprepared marker');
      await gate.acceptSnapshot(OwnershipSnapshot('1',c.allowedCtl('12'),const [],const []));
      expect(await gate.signingRevision(),'12');
      now=now.add(const Duration(minutes:5));
      await worker.runDue();
      final after=(await q.get(data.challengeId))!;
      print('COLD_RECEIVED_RETRY raw=$raw snapshots=$snapshots ready=${await gate.signingRevision()} state=${after.state} firstId=${first.receivedRequestId} afterId=${after.receivedRequestId}');
      expect(raw,1,reason:'after Ready is restored, a new local request with no submitted body must be recoverable');
    });
    await task.prepared;task.start();await task.actual;
  });
}
