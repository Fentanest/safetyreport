import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/ownership/egress_http.dart';
// ignore_for_file: avoid_print, empty_catches, unused_import
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import '../v3/upload_test.dart' as f;
import './common_status_test.dart' as c;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('own-r3-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    await store.setMeta('db_incarnation', 'db-fixture');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {'id': 1, 'format_version': 1, 'db_incarnation': 'db-fixture', 'auth_generation': 1, 'phase': 'stable', 'owner_id': '33333333-3333-4333-8333-333333333333', 'login_instance': 'login-b'});
    gate = (await OwnershipUploadGate.forStore(store, readIdentity: () async => const auth.AuthSessionIdentity(owner: '33333333-3333-4333-8333-333333333333', loginInstance: 'login-b')))!;
  });
  tearDown(() async { await CommunityStore.closeForTest(store.path); await dir.delete(recursive: true); });
  // EM-P2-H: the token (auth) HTTP of a lane is part of the SAME wire budget.
  test('EM-P2-H: token refresh HTTP counts against the slice total', () async {
    var sink=0;
    final raw=MockClient((req)async{sink++;return http.Response('{}',200);});
    final budget=SliceSendBudget(maxRequests:4,maxControl:2,maxTotal:1,deadline:DateTime.now().toUtc().add(const Duration(minutes:5)));
    final api=V3Http(origin:'https://h.invalid',publicKey:'p',client:raw,
      token:({rejected})async{
        // what CommunityAuthService does for a refresh: an authPrep request
        await sendViaEgress(sink:raw,origin:'https://h.invalid',publicKey:'p',accessToken:null,
          packet:FrozenPacket(kind:EgressKind.authPrep,route:'auth/v1/token?grant_type=refresh_token',body:const{},jsonEncoding:true,anonymous:true));
        return 'tok';
      },current:()async=>true,sendBudget:budget);
    try{await api.post('community-ingest-v3/receipts',{'protocol':3});}on V3Failure{}
    expect(sink,lessThanOrEqualTo(1),reason:'maxTotal=1: the token HTTP and the outer request share one wire total');
    expect(budget.committed+budget.controlCommitted,lessThanOrEqualTo(1));
  });

  // EM-P2-J: a probe lease taken at admission is returned when the request is
  // refused BEFORE submission (and that is not recorded as a network failure).
  test('EM-P2-J: pre-submit refusal returns the cloud probe lease', () async {
    var now=DateTime.utc(2026,11,4,12);
    final cloud=CloudAvailability(store,'https://j.invalid',now:()=>now);
    CloudAvailability.shared=cloud;
    addTearDown((){CloudAvailability.shared=null;});
    await cloud.failed(statusCode: 503);
    now=now.add(const Duration(hours:1)); // cooldown over -> next request is the probe
    final failuresBefore=await cloud.consecutiveFailures();
    await expectLater(
      sendStreamedViaEgress(sink:MockClient((r)async=>http.Response('{}',200)),origin:'https://j.invalid',publicKey:'p',accessToken:'t',gate:gate,
        packet:FrozenPacket(kind:EgressKind.v2Raw,route:'community-ingest',body:const{'events':[]},jsonEncoding:true)),
      throwsA(isA<V3Failure>()),
    );
    final probe=await cloud.admit(http.Request('POST',Uri.parse('https://j.invalid/')));
    expect(probe.refusal,isNull,reason:'the lease of the refused request was handed back');
    expect(await cloud.consecutiveFailures(),failuresBefore,reason:'nothing was sent: no network failure recorded');
  });
}
