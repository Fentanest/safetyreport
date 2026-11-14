// ignore_for_file: avoid_print, empty_catches, unused_import, unused_shown_name
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'package:flutter/services.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/challenge/challenge_http.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';
import 'package:safetyreport/community/v3/canonical.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import '../../support/authorized_sql_fixture.dart';
import '../challenge/m1e_support.dart' as data;
import './common_status_test.dart' as c;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  OwnershipEgress.debugRecordSubmissions = true;
  late AuthorizedSqlFixture f;
  late ChallengeJob job, fresh;
  late String rid;
  setUp(() async {
    f=AuthorizedSqlFixture(); await f.open();
    await f.base.store.db.update('auth_authority',{'owner_id':data.account},where:'id=1');
    f.base.session=const core.ExternalAuthSession(ownerId:data.account,loginInstance:'A-1',usable:true);
    await f.base.store.setContext({...data.liveContext(),'contributor_fingerprint':'fp'});
    f.scope.addAll({'dataset':data.dataset,'connection':data.connection,'grant':data.grant,'epoch':7});
    final q=ChallengeStore(f.base.store.db,v3StateScope(owner:data.account,dataset:data.dataset,local:f.scope['local'] as String));
    await ChallengeStore.initialize(q.ex);
    await q.enqueueFromAck(uploadRequestId:'fixture',ack:{'challenge':data.challengeJson()},now:data.t0);
    final claimed=(await q.claim(owner:'test',now:data.t0))!;
    fresh=claimed; // before the durable ID exists (a NEW received)
    rid=(await q.ensureReceivedRequestId(claimed))!;
    job=(await q.get(data.challengeId))!;
  });
  tearDown(() async=>f.close());
  OwnershipSnapshot snap(String r)=>OwnershipSnapshot(r,c.allowedCtl(r),const [],const []);

  test('ACR received committed replay must preserve the original body after snapshot revision changes',()async{
    final task=f.prepare<void>('recv-replay',(unit)async{
      final gate=OwnershipUploadGate.forCurrentUnit()!;
      await gate.acceptSnapshot(snap('9'));
      final bodies=<Map<String,Object?>>[];String? committedDigest;
      final t=ChallengeHttpTransport(origin:'https://acr.invalid',publicKey:'public',client:MockClient((r)async{
        final b=(jsonDecode(r.body) as Map).cast<String,Object?>();bodies.add(b);
        final digest=canonicalV3(b);
        if(committedDigest==null){committedDigest=digest;throw TimeoutException('response lost AFTER synthetic commit');}
        if(digest!=committedDigest)return http.Response(jsonEncode({'error':{'code':'request_conflict'}}),409);
        return http.Response(jsonEncode({'protocol':3,'challenge_id':data.challengeId,'received_at':data.t0.toIso8601String(),'finalized':false,'outcome':null}),200);
      }),identity:()async=>(owner:data.account,loginEpoch:'A-1'),token:({rejected})async=>'synthetic',clock:()=>data.t0.add(const Duration(seconds:1)));
      expect(await t.sendReceived(fresh,rid),isA<ReceivedRetry>());
      await gate.acceptSnapshot(snap('12'));
      final submittedBefore=OwnershipEgress.debugSubmitted.length;
      final second=await t.sendReceived(job,rid);
      expect(OwnershipEgress.debugSubmitted.length-submittedBefore,1,reason:'the raw sink was entered once, through a CommitPermit');
      print('ACR RECEIVED replay: id=${bodies.map((b)=>b['request_id']).toList()} acr=${bodies.map((b)=>b['account_control_revision']).toList()} outcome=${second.runtimeType}');
      File('/dev/null').writeAsStringSync(jsonEncode(bodies));
      expect(second,isA<ReceivedAck>(),reason:'4fe8a877 checks stored received request digest before ACR: exact old bytes must replay');
    });
    await task.prepared;task.start();await task.actual;
  });

  test('ACR received stale retry must not repeat old revision without a refresh',()async{
    final task=f.prepare<void>('recv-stale',(unit)async{
      final gate=OwnershipUploadGate.forCurrentUnit()!;await gate.acceptSnapshot(snap('9'));
      final bodies=<Map<String,Object?>>[];var snapshots=0,now=data.t0.add(const Duration(seconds:1));
      final t=ChallengeHttpTransport(origin:'https://acr.invalid',publicKey:'public',client:MockClient((r)async{
        if(r.url.path.endsWith('ownership-status')){snapshots++;return http.Response(jsonEncode(c.page(account:c.allowedCtl('12'))),200);}
        bodies.add((jsonDecode(r.body) as Map).cast<String,Object?>());
        return http.Response(jsonEncode({'error':{'code':'ownership_refresh_required'},'account_upload':c.allowedCtl('12')}),403);
      }),identity:()async=>(owner:data.account,loginEpoch:'A-1'),token:({rejected})async=>'synthetic',clock:()=>now);
      for(var i=0;i<3;i++){await t.sendReceived(i==0?fresh:job,rid);now=now.add(const Duration(minutes:10));}
      print('ACR RECEIVED stale: snapshotReads=$snapshots acr=${bodies.map((b)=>b['account_control_revision']).toList()}');
      expect(bodies.length,lessThanOrEqualTo(1),reason:'after refresh_required, no further old-revision mutation before a complete snapshot');
    });
    await task.prepared;task.start();await task.actual;
  });
  // EM-P2-E: a durable ID WITHOUT a pin proves no wire version (an unreleased
  // build also stored only the ID while sending the 4-field ACR body), so the
  // row is held — no body is ever invented for it.
  for(final committedShape in ['three-field','four-field-acr']) {
    test('ambiguous durable received id ($committedShape) is held: no body is invented',()async{
      final task=f.prepare<void>('recv-ambiguous-$committedShape',(unit)async{
        final gate=OwnershipUploadGate.forCurrentUnit()!;await gate.acceptSnapshot(snap('9'));
        var raw=0;
        final t=ChallengeHttpTransport(origin:'https://acr.invalid',publicKey:'public',client:MockClient((r)async{raw++;return http.Response(jsonEncode({'protocol':3,'challenge_id':data.challengeId,'received_at':data.t0.toIso8601String(),'finalized':false,'outcome':null}),200);}),identity:()async=>(owner:data.account,loginEpoch:'A-1'),token:({rejected})async=>'synthetic',clock:()=>data.t0.add(const Duration(seconds:1)));
        final result=await t.sendReceived(job,rid);
        expect(result,isA<ReceivedRetry>());
        expect(raw,0,reason:'neither the 3-field nor a 4-field body may be invented for an unproven wire version');
      });await task.prepared;task.start();await task.actual;
    });
  }

  test('EM-P2-C: a challenge that expires while the native fence is awaited is never sent',()async{
    final task=f.prepare<void>('recv-expiry-in-fence',(unit)async{
      final gate=OwnershipUploadGate.forCurrentUnit()!;await gate.acceptSnapshot(snap('9'));
      var raw=0;var clock=data.t0.add(const Duration(seconds:1));
      final released=Completer<void>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(NativePublicationBackend.channel,(call)async{
        if(call.method=='ownershipPublicationAcquire'){
          // hold the lease until the test lets the other engine go
          if(!released.isCompleted)return false;
          return true;
        }
        return null;
      });
      PublicationFence.backend=const NativePublicationBackend();
      addTearDown((){PublicationFence.backend=null;});
      final t=ChallengeHttpTransport(origin:'https://acr.invalid',publicKey:'public',client:MockClient((r)async{raw++;return http.Response('{}',200);}),identity:()async=>(owner:data.account,loginEpoch:'A-1'),token:({rejected})async=>'synthetic',clock:()=>clock);
      final sending=t.sendReceived(fresh,rid);
      await Future<void>.delayed(const Duration(milliseconds:50));
      clock=fresh.challenge.expiresAt.add(const Duration(seconds:1)); // expires while waiting
      released.complete();
      final result=await sending;
      expect(raw,0,reason:'the deadline is re-checked in the final window, after the fence wait');
      expect(result,isA<ReceivedExpired>());
    });await task.prepared;task.start();await task.actual;
  });

}
