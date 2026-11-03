// ignore_for_file: avoid_print, empty_catches, unused_import
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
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
    fresh=(await q.claim(owner:'test',now:data.t0))!;rid=(await q.ensureReceivedRequestId(fresh))!;
  });
  tearDown(()=>f.close());
  test('a control-floor hold immediately refreshes a fresh received request',()async {
    final task=f.prepare<void>('floor-recovery',(unit)async {
      final gate=OwnershipUploadGate.forCurrentUnit()!;
      await gate.acceptSnapshot(OwnershipSnapshot('1',c.allowedCtl('9'),const [],const []));
      await gate.accept({'account_upload':c.allowedCtl('12')},OwnershipControlSource.receipts);
      expect(await gate.signingRevision(),isNull);
      var snapshots=0,raw=0;
      final sink=PermitSpy((r) {
        if(r.url.path.endsWith('/ownership-status')) {snapshots++;return c.page(account:c.allowedCtl('12'));}
        raw++;return {'protocol':3,'challenge_id':data.challengeId,'received_at':data.t0.toIso8601String(),'finalized':false,'outcome':null};
      });
      final result=await ChallengeHttpTransport(origin:'https://floor.invalid',publicKey:'p',client:sink,identity:()async=>(owner:data.account,loginEpoch:'A-1'),token:({rejected})async=>'synthetic',clock:()=>data.t0).sendReceived(fresh,rid);
      print('FLOOR_RECOVERY readiness=${(await gate.readiness()).runtimeType} snapshots=$snapshots raw=$raw result=${result.runtimeType}');
      expect(snapshots,1,reason:'a higher observed control makes the current snapshot due immediately, even inside five minutes');
      expect(result,isA<ReceivedAck>());
      expect(raw,1);
    });
    await task.prepared;task.start();await task.actual;
  });
}
