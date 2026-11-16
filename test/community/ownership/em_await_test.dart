// ignore_for_file: avoid_print, empty_catches, unused_import, curly_braces_in_flow_control_structures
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
import 'package:safetyreport/community/ownership/send_coordinator.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/upload/community_ingest_client.dart';
import './common_status_test.dart' as c;
import '../v3/upload_test.dart' as f;
import 'package:safetyreport/community/v3/upload.dart';

class WaitingState extends f.Memory {
  final entered=Completer<void>(),release=Completer<void>();
  @override
  Future<void> write(String key,Map<String,Object?> value) async {
    if(key.startsWith('batch:')&&!entered.isCompleted) {
      entered.complete();
      await release.future;
    }
    await super.write(key,value);
  }
}

class WaitingBudget implements SendBudget {
  final entered = Completer<void>(), release = Completer<void>();
  @override
  Future<BudgetReservation?> reserve({bool control = false}) async {
    entered.complete();
    await release.future;
    return BudgetReservation.unlimited();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  late DateTime now;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('review-e697-await-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    await store.setMeta('db_incarnation','db-fixture');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {'id':1,'format_version':1,'db_incarnation':'db-fixture','auth_generation':1,'phase':'stable','owner_id':'33333333-3333-4333-8333-333333333333','login_instance':'login-b'});
    now = DateTime.now().toUtc();
    gate = (await OwnershipUploadGate.forStore(store, clock:()=>now, readIdentity:() async=>const auth.AuthSessionIdentity(owner:'33333333-3333-4333-8333-333333333333',loginInstance:'login-b')))!;
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive:true);
  });
  OwnershipSnapshot snap(String revision, String control, {bool excluded=false}) => OwnershipSnapshot(revision,c.allowedCtl(control),[if(excluded) OwnershipExclusion.parse(c.exJson(c.e1,v3SourceKey('r')))],const []);

  test('pre-error in-flight snapshot must not clear a later refresh_required', () async {
    await gate.acceptSnapshot(snap('1','9'));
    now = now.add(const Duration(minutes:6));
    final entered=Completer<void>(), release=Completer<OwnershipSnapshot?>();
    final refreshing=gate.refreshSnapshotIfDue(() async {
      entered.complete();
      return release.future;
    });
    await entered.future;
    await gate.markRefreshNeeded();
    expect(await gate.signingRevision(),isNull);
    release.complete(snap('1','9'));
    await refreshing;
    final revision=await gate.signingRevision();
    print('PRE_ERROR_FETCH signingRevision=$revision');
    expect(revision,isNull,reason:'only a fetch begun AFTER invalidation may restore Ready');
  });

  test('expired applied snapshot must not issue a fresh signing revision', () async {
    await gate.acceptSnapshot(snap('1','9'));
    now = now.add(const Duration(hours:2));
    final revision=await gate.signingRevision();
    print('EXPIRED_VIEW signingRevision=$revision');
    expect(revision,isNull,reason:'D95 expiry must stop fresh signing, before Keystore/session/sequence');
  });

  test('v2 final boundary must reject actual excluded source refs', () async {
    await gate.acceptSnapshot(snap('2','10',excluded:true));
    var raw=0;
    final sink=MockClient((request) async {raw++;return http.Response('{}',200);});
    final client=CommunityIngestClient(supabaseUrl:'https://e.invalid',publishableKey:'p',httpClient:sink);
    await client.postEnvelopeBytes('token',utf8.encode(jsonEncode({
      'protocol':2,'contract':'community-ingest-v2','source_app':'safetyreport-mobile','source_mode':'standalone',
      'connection_id':'11111111-1111-4111-8111-111111111111','consent_grant_id':'22222222-2222-4222-8222-222222222222',
      'policy_version':'2026-10-28.1','client_version':'2.7.0','parser_version':'mobile-parser-4','trigger':'manual',
      'account_control_revision':'10','events':[{'source_report_id':'r'}]
    })),ownership:gate);
    print('V2_EXCLUSION raw=$raw');
    expect(raw,0,reason:'v2 raw must enforce the same source exclusion policy as the v3 final sink');
  });

  test('current changing during a budget wait must refuse readControl', () async {
    var current=true, raw=0;
    final budget=WaitingBudget();
    final api=V3Http(origin:'https://e.invalid',publicKey:'p',client:MockClient((request)async{raw++;return http.Response('{}',200);}),token:({rejected})async=>'token',current:()async=>current,sendBudget:budget)..ownershipGate=gate;
    final sending=api.post('community-ingest-v3/receipts',{'protocol':3});
    await budget.entered.future;
    current=false;
    budget.release.complete();
    try{await sending;}on V3Failure{}
    print('CONTEXT_AFTER_BUDGET raw=$raw');
    expect(raw,0,reason:'a readControl exemption must not waive the final execution identity check');
  });

  test('a fresh body signed with an earlier same-ACR pin is not re-stamped', () async {
    await gate.acceptSnapshot(snap('1','9'));
    var raw=0;
    final api=V3Http(origin:'https://e.invalid',publicKey:'p',client:MockClient((r)async {raw++;return http.Response('{}',200);}),token:({rejected})async=>'token',current:()async=>true)..ownershipGate=gate;
    final pinA=(await api.signingPin())!;
    expect(pinA.acr,'9');
    final oldPacket={'account_control_revision':'9','request_id':'11111111-1111-4111-8111-111111111111'};
    // Another in-flight preparer observes a newer lists revision with the same
    // control (e.g. reupload requirement progress). The original preparer's
    // pin must not be replaced by the last value in a per-ACR map.
    api.notePreparation('11111111-1111-4111-8111-111111111111',pinA.stamp); // what the builder does for packet A
    await gate.acceptSnapshot(snap('2','9'));
    expect((await api.signingPin())!.acr,'9'); // another preparer sees the newer view
    try{await api.post('community-ingest-v3/campaign/manifest',oldPacket);}on V3Failure{}
    print('PIN_RESTAMP raw=$raw');
    expect(raw,0,reason:'the exact AppliedView pin must travel with each signed packet, not only an ACR map entry');
  });

  for(final point in ['sequence','sign','durable']) {
    test('positive await matrix: exclusion published during $point stops raw',()async {
      await gate.acceptSnapshot(snap('1','9'));
      final entered=Completer<void>(),release=Completer<void>();
      final state=point=='durable'?WaitingState():f.Memory();
      var raw=0;
      final api=V3Http(origin:'https://e.invalid',publicKey:'p',client:MockClient((r)async {
        if(r.url.path.endsWith('/community-account/status'))return http.Response(jsonEncode({'account_upload':c.allowedCtl('9')}),200);
        raw++;return http.Response('{}',200);
      }),token:({rejected})async=>'token',current:()async=>true)..ownershipGate=gate;
      final lane=V3Upload(runId:()async=>'11111111-1111-4111-8111-111111111111',state:state,api:api,session:()async=>f.issued(),
        sequence:(_)async {if(point=='sequence'){entered.complete();await release.future;}return 1;},
        sign:(_)async {if(point=='sign'){entered.complete();await release.future;}return Uint8List.fromList([0x30,6,2,1,1,2,1,1]);},current:()async=>true);
      final running=lane.run(inputs:[f.input('r')],version:'2.7.0',trigger:'manual',datasetKey:'a'*64);
      if(state is WaitingState)await state.entered.future;else await entered.future;
      await gate.acceptSnapshot(snap('2','10',excluded:true));
      if(state is WaitingState)state.release.complete();else release.complete();
      try{await running;}on V3Failure{}
      print('AWAIT_POSITIVE point=$point raw=$raw');
      expect(raw,0);
      expect(await state.entries('ack:'),isEmpty);
    });
  }
}
