// ignore_for_file: avoid_print, empty_catches, unused_import, curly_braces_in_flow_control_structures
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/ownership/egress_http.dart';
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'package:safetyreport/community/v3/client.dart';
import './common_status_test.dart' as c;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  setUp(()async {
    sqfliteFfiInit();dir=await Directory.systemTemp.createTemp('review-7206-window-');
    store=await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', path:'${dir.path}/community.db',factory:databaseFactoryFfi);
    await store.setMeta('db_incarnation','db-fixture');await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority',{'id':1,'format_version':1,'db_incarnation':'db-fixture','auth_generation':1,'phase':'stable','owner_id':'33333333-3333-4333-8333-333333333333','login_instance':'login-b'});
    gate=(await OwnershipUploadGate.forStore(store,readIdentity:()async=>const auth.AuthSessionIdentity(owner:'33333333-3333-4333-8333-333333333333',loginInstance:'login-b')))!;
  });
  tearDown(()async {await CommunityStore.closeForTest(store.path);await dir.delete(recursive:true);});
  OwnershipSnapshot snap(String rev,String acr)=>OwnershipSnapshot(rev,c.allowedCtl(acr),const [],const []);
  Map<String,Object?> manifest()=> (jsonDecode(File('test/community/ownership/fixtures/valid_manifest_bodies.json').readAsStringSync()) as List).first.cast<String,Object?>();

  for(final route in ['community-ingest-v3/receipts','community-ingest-v3/campaign/manifest']) {
    test('execution expires during final SQLite readiness read: $route',()async {
      await gate.acceptSnapshot(snap('1','9'));
      final entered=Completer<void>(),release=Completer<void>();
      var pauseNext=false,executionLive=true,currentCalls=0,raw=0;
      final delayed=OwnershipUploadGate(owner:gate.owner,loginInstance:gate.loginInstance,dbNamespace:gate.dbNamespace,
        readIdentity:gate.readIdentity,current:gate.current,currentInTx:gate.currentInTx,
        sql:<T>(action)async {
          if(pauseNext){pauseNext=false;entered.complete();await release.future;}
          return gate.sql(action);
        });
      final api=V3Http(origin:'https://r.invalid',publicKey:'p',client:MockClient((r)async {raw++;return http.Response('{}',200);}),
        token:({rejected})async=>'synthetic',current:()async {
          currentCalls++;
          if(currentCalls==2)pauseNext=true; // the NEXT sql is the final readiness read (window check follows it)
          return executionLive;
        })..ownershipGate=delayed;
      final body=route.endsWith('/receipts')?<String,Object?>{'protocol':3,'event_ids':const []}:manifest();
      final sending=()async{try{await api.post(route,body);}on V3Failure{}}();
      await entered.future.timeout(const Duration(seconds:10));
      executionLive=false;release.complete();await sending;
      print('READINESS_GAP route=$route raw=$raw currentCalls=$currentCalls');
      expect(raw,0,reason:'the last execution check must follow, not precede, the final awaited readiness read');
    });
  }

  test('auth preparation uses control cap without consuming a business slot',()async {
    var wire=0;
    final routes=<String>[];
    final sink=MockClient((r)async {wire++;routes.add(r.url.path);return http.Response('{}',200);});
    final budget=SliceSendBudget(maxRequests:1,maxControl:1,maxTotal:2,deadline:DateTime.now().toUtc().add(const Duration(minutes:1)));
    final api=V3Http(origin:'https://r.invalid',publicKey:'p',client:sink,current:()async=>true,sendBudget:budget,
      token:({rejected})async {
        await sendViaEgress(sink:sink,origin:'https://r.invalid',publicKey:'p',packet:FrozenPacket(kind:EgressKind.authPrep,route:'auth/v1/token?grant_type=refresh_token',body:const {},anonymous:true));
        return 'synthetic';
      });
    try{await api.post('community-ingest-v3/receipts',{'protocol':3,'event_ids':const []});}on V3Failure{}
    print('AUTH_COUNTERS wire=$wire business=${budget.committed} control=${budget.controlCommitted} routes=$routes');
    expect(wire,2,reason:'one control/auth + one business request are allowed by the explicit two caps');
    expect(budget.committed,1);expect(budget.controlCommitted,1);
  });

  test('a fresh fetch below the observed denial control must not restore Ready',()async {
    await gate.acceptSnapshot(snap('1','9'));
    final api=V3Http(origin:'https://r.invalid',publicKey:'p',client:MockClient((r)async=>http.Response(jsonEncode({
      'error':{'code':'ownership_refresh_required','request_id':manifest()['request_id']},'account_upload':c.allowedCtl('12')
    }),403)),token:({rejected})async=>'synthetic',current:()async=>true)..ownershipGate=gate;
    try{await api.post('community-ingest-v3/campaign/manifest',manifest());}on V3Failure{}
    expect(await gate.signingRevision(),isNull);
    await gate.refreshSnapshotIfDue(()async=>snap('2','9'));
    final acr=await gate.signingRevision();
    print('DENIAL_CONTROL_FLOOR expected_minimum=12 actual=$acr');
    expect(acr,isNull,reason:'D95: even a post-error fetch cannot re-authorize a snapshot below the observed control');
  });

  test('bounded pin cache cannot silently discard a pending packet pin',()async {
    await gate.acceptSnapshot(snap('1','9'));
    var raw=0;
    final api=V3Http(origin:'https://r.invalid',publicKey:'p',client:MockClient((r)async {raw++;return http.Response('{}',200);}),token:({rejected})async=>'synthetic',current:()async=>true)..ownershipGate=gate;
    final body=manifest(),original=(await api.signingPin())!;
    api.notePreparation(body['request_id'] as String,original.stamp);
    await gate.acceptSnapshot(snap('2','9'));
    final newer=(await api.signingPin())!;
    expect(newer.stamp,isNot(original.stamp));
    for(var n=0;n<512;n++)api.notePreparation('00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}',newer.stamp);
    try{await api.post('community-ingest-v3/campaign/manifest',body);}on V3Failure{}
    print('PIN_EVICTION raw=$raw');
    expect(raw,0,reason:'evicting a pin may hold/rebuild, never silently downgrade a fresh packet to unchecked-by-stamp');
  });
}
