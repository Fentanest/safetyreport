import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'support_summary_test.dart' show blocked;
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
  V3Upload uploader(f.Memory state, V3Api api) => V3Upload(runId: () async => '11111111-1111-4111-8111-111111111111', state: state, api: api, session: () async => f.issued(), sequence: (_) async => 1, sign: (_) async => Uint8List.fromList([0x30,6,2,1,1,2,1,1]), current: () async => true);
  OwnershipSnapshot snapshot(String rev, bool excluded) => OwnershipSnapshot(rev, c.allowedCtl('9'), [if (excluded) OwnershipExclusion.parse(c.exJson(c.e1, v3SourceKey('r')))], const []);

  test('a warm status from another transport still applies a new ownership hold', () async {
    await gate.acceptSnapshot(snapshot('1', false));
    final cache = StatusReadCache();
    final response = {'account_upload': {...blocked(), 'revision': '10'}};
    await cache.read(origin: 'https://r3.invalid', publicKey: 'public',
      token: 'synthetic', connection: null, load: () async => response);
    var sends = 0;
    final api = V3Http(origin: 'https://r3.invalid', publicKey: 'public',
      client: MockClient((r) async { sends++; return http.Response('{}', 200); }),
      token: ({rejected}) async => 'synthetic', current: () async => true,
      statusReads: cache, ownershipGate: gate);
    await api.post('community-account/status', {'protocol': 1});
    expect(sends, 0);
    expect((await gate.read())!.blocked, true);
    await expectLater(gate.requireAllowed(), throwsA(isA<OwnershipUploadHold>()));
  });

  for (final failure in ['503', 'not-ready']) {
    test('R3 cold snapshot $failure must hold raw while no snapshot is applied', () async {
      expect(await gate.readSnapshot(), isNull);
      final peer = f.Api(); var snapshots = 0;
      final api = V3Http(origin: 'https://r3.invalid', publicKey: 'public', client: MockClient((req) async {
        final route = req.url.path.split('/functions/v1/').last;
        final body = (jsonDecode(utf8.decode(req.headers['content-encoding']=='gzip' ? gzip.decode(req.bodyBytes) : req.bodyBytes)) as Map).cast<String,Object?>();
        if (route == 'community-account/status') return http.Response(jsonEncode({'account_upload': c.allowedCtl('9')}), 200);
        if (route.endsWith('/ownership-status')) {
          snapshots++;
          return failure == '503' ? http.Response(jsonEncode({'error': {'code':'server_unavailable','retryable':true}}),503) : http.Response(jsonEncode({'ready':false}),200);
        }
        return http.Response(jsonEncode(await peer.post(route,body,compressed:route=='community-ingest-v3')),200);
      }), token: ({rejected}) async => 'synthetic', current: () async => true)..ownershipGate = gate;
      try { await uploader(f.Memory(),api).run(inputs:[f.input('r')],version:'2.7.0',trigger:'manual',datasetKey:'a'*64); } on V3Failure { /* a hold is allowed */ }
      print('R3 snapshotFailure=$failure snapshots=$snapshots stored=${await gate.readSnapshot()} rawPOSTs=${peer.sent.length}');
      expect(snapshots,1);
      expect(peer.sent,isEmpty,reason:'failed/not-ready snapshot is unknown, not an empty exclusion list');
    });
  }

  test('R3 an exclusion applied during the async send budget must hold raw', () async {
    await gate.acceptSnapshot(snapshot('1',false));
    final factory=uploader(f.Memory(),f.NoApi());
    final event=await factory.event(f.input('r'));
    final signed=await signV3Batch(v3Envelope(session:f.issued(),events:[event],sequence:1,runId:'11111111-1111-4111-8111-111111111111',version:'2.7.0',trigger:'manual',accountControlRevision:'9'),(_)async=>Uint8List.fromList([0x30,6,2,1,1,2,1,1]));
    final entered = Completer<void>(), release = Completer<void>(); var gates = 0, rawSends = 0;
    final api = V3Http(origin:'https://r3.invalid',publicKey:'public',client:MockClient((req)async {
      if (req.url.path.endsWith('/community-account/status')) return http.Response(jsonEncode({'account_upload':c.allowedCtl('9')}),200);
      rawSends++;final body=jsonDecode(utf8.decode(gzip.decode(req.bodyBytes))) as Map;return http.Response(jsonEncode({'error':{'code':'ownership_refresh_required','request_id':body['request_id']},'account_upload':c.allowedCtl('10')}),403);
    }),token:({rejected})async=>'synthetic',current:()async=>true,sendGate:()async {
      gates++;
      if (gates==2) { entered.complete(); await release.future; }
      return true;
    })..ownershipGate=gate;
    final sending=api.post('community-ingest-v3',signed.body,compressed:true);
    await entered.future.timeout(const Duration(seconds:10));
    expect(await gate.acceptSnapshot(OwnershipSnapshot('2',c.allowedCtl('10'),[OwnershipExclusion.parse(c.exJson(c.e1,v3SourceKey('r')))],const [])),isTrue);
    release.complete();
    try { await sending; } on V3Failure catch(e) { expect(['ownership_blocked','ownership_refresh_required'],contains(e.code)); }
    print('R3 budgetWait gates=$gates localExclusions=${await gate.excludedSourceKeys()} rawPOSTs=$rawSends');
    expect(rawSends,0,reason:'snapshot commit completed before the budget gate returned and client.send started');
  });

  test('D95 §4: a refused attempt returns its reservation; committed budget stays 0', () async {
    await gate.acceptSnapshot(snapshot('1',false));
    final factory=uploader(f.Memory(),f.NoApi());
    final event=await factory.event(f.input('r'));
    final signed=await signV3Batch(v3Envelope(session:f.issued(),events:[event],sequence:1,runId:'11111111-1111-4111-8111-111111111111',version:'2.7.0',trigger:'manual',accountControlRevision:'9'),(_)async=>Uint8List.fromList([0x30,6,2,1,1,2,1,1]));
    final budget=SliceSendBudget(maxRequests:4,deadline:DateTime.now().toUtc().add(const Duration(minutes:5)));
    var raw=0;
    final api=V3Http(origin:'https://r3.invalid',publicKey:'public',client:MockClient((req)async{
      if(req.url.path.endsWith('/community-account/status'))return http.Response(jsonEncode({'account_upload':c.allowedCtl('9')}),200);
      raw++;return http.Response('{}',200);
    }),token:({rejected})async=>'synthetic',current:()async=>true,sendBudget:budget)..ownershipGate=gate;
    // the status read of checkOwnership consumed one control attempt
    final slow=api.post('community-ingest-v3',signed.body,compressed:true);
    // exclusion commits before the fenced final commit of the envelope
    expect(await gate.acceptSnapshot(OwnershipSnapshot('2',c.allowedCtl('10'),[OwnershipExclusion.parse(c.exJson(c.e1,v3SourceKey('r')))],const [])),isTrue);
    try{await slow;}on V3Failure{}
    expect(raw,0);
    expect(budget.outstanding,0,reason:'reservation handed back');
    expect(budget.committed,lessThanOrEqualTo(1),reason:'only the status read may be committed');
  });

  test('D95 §3.3: the gate publishes ONLY outside a send window (publisher uses the fence)', () async {
    await gate.acceptSnapshot(snapshot('1',false));
    final entered=Completer<void>(), release=Completer<void>();
    final window=PublicationFence.forDb(gate.dbNamespace).exclusive(() async { entered.complete(); await release.future; });
    await entered.future;
    var published=false;
    final publishing=gate.acceptSnapshot(OwnershipSnapshot('2',c.allowedCtl('10'),[OwnershipExclusion.parse(c.exJson(c.e1,v3SourceKey('r')))],const [])).then((v){published=true;return v;});
    await Future<void>.delayed(const Duration(milliseconds:50));
    expect(published,isFalse,reason:'a publisher must wait while a final send window is open');
    release.complete();
    await window;
    expect(await publishing,isTrue);
  });

  test('D100-2: control reads share the slice deadline and the business+control total', () async {
    var now=DateTime.utc(2026,11,4,12);
    final budget=SliceSendBudget(maxRequests:2,maxControl:2,maxTotal:3,deadline:now.add(const Duration(seconds:10)),clock:()=>now);
    final b1=await budget.reserve(), b2=await budget.reserve();
    final c1=await budget.reserve(control:true);
    expect(b1,isNotNull);expect(b2,isNotNull);expect(c1,isNotNull);
    expect(await budget.reserve(control:true),isNull,reason:'sum cap 3 reached although control cap is 2');
    expect(await budget.reserve(),isNull,reason:'business cap 2 reached');
    c1!.cancel();
    expect(await budget.reserve(control:true),isNotNull,reason:'a returned reservation frees the sum');
    now=now.add(const Duration(seconds:11));
    expect(await budget.reserve(control:true),isNull,reason:'ONE deadline also stops control reads');
  });

  test('D100-2: a snapshot with more pages than the control cap is never applied (no partial)', () async {
    // 3 pages needed (101 reuploads) but only 2 control attempts are allowed.
    final re=[for(var i=1;i<=201;i++) {...c.reJson('66666666-6666-4666-8666-${i.toString().padLeft(12,'0')}'),'report_ref':c.refJson(v3SourceKey('report-$i'))}];
    var pageCalls=0;
    final budget=SliceSendBudget(maxRequests:4,maxControl:2,deadline:DateTime.now().toUtc().add(const Duration(minutes:5)));
    final api=V3Http(origin:'https://r3.invalid',publicKey:'public',client:MockClient((req)async{
      if(req.url.path.endsWith('/ownership-status')){
        final body=jsonDecode(req.body) as Map;
        final after=body['after_reupload_id'];
        final start=after==null?0:re.indexWhere((r)=>r['reupload_id']==after)+1;
        final chunk=re.skip(start).take(100).toList();
        final more=start+chunk.length<re.length;
        pageCalls++;
        return http.Response(jsonEncode(c.page(re:chunk,nextEx:more?c.e1:null,nextRe:more?chunk.last['reupload_id'] as String:null)),200);
      }
      return http.Response('{}',200);
    }),token:({rejected})async=>'synthetic',current:()async=>true,sendBudget:budget)..ownershipGate=gate;
    await api.refreshOwnershipRulesIfDue();
    expect(pageCalls,2,reason:'bounded by the control cap, not unbounded paging');
    expect(budget.controlCommitted,2);
    expect(await gate.readSnapshot(),isNull,reason:'incomplete is not Ready');
    expect(await gate.signingRevision(),isNull);
  });
}
