// ignore_for_file: avoid_print, empty_catches, unused_import, unused_shown_name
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
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/wire.dart';
import '../v3/upload_test.dart' as f;
import './common_status_test.dart' as c;
import './support_summary_test.dart' show blocked;
import './enforcement_test.dart' show reFor;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  late auth.AuthSessionIdentity identity;
  setUp(() async {
    sqfliteFfiInit();
    dir=await Directory.systemTemp.createTemp('own-review-probe-');
    store=await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', path:'${dir.path}/community.db', factory:databaseFactoryFfi);
    await store.setMeta('db_incarnation','db-fixture');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {'id':1,'format_version':1,'db_incarnation':'db-fixture','auth_generation':1,'phase':'stable','owner_id':'33333333-3333-4333-8333-333333333333','login_instance':'login-b'});
    identity=const auth.AuthSessionIdentity(owner:'33333333-3333-4333-8333-333333333333',loginInstance:'login-b');
    gate=(await OwnershipUploadGate.forStore(store,readIdentity:() async=>identity))!;
    await store.db.execute('CREATE TABLE reports(ID TEXT PRIMARY KEY)');
    await store.db.insert('reports',{'ID':'r'});
  });
  tearDown(() async { await CommunityStore.closeForTest(store.path); await dir.delete(recursive:true); });
  OwnershipSnapshot snapshot({String control='9', bool excluded=true, String? requiredRevision}) => OwnershipSnapshot('1',c.allowedCtl(control),[if(excluded) OwnershipExclusion.parse(c.exJson(c.e1,v3SourceKey('r')))],[if(requiredRevision!=null) OwnershipReupload.parse({...reFor('r','1',c.r1),'content_revision':requiredRevision})]);
  V3Upload lane(V3State state,f.Api api,{Future<OwnershipLocalRules?> Function()? rules})=>V3Upload(runId:()async=>'11111111-1111-4111-8111-111111111111',state:state,api:api,session:()async=>f.issued(),sequence:(_)async=>1,sign:(_)async=>Uint8List.fromList([0x30,6,2,1,1,2,1,1]),current:()async=>true,ownershipRules:rules);
  Future<V3OutboxDrain> drain(V3SourceQueue q)=>collectV3OutboxInputs(source:V3StoredSource(db:store.db,current:()async=>true,load:(id)async=>RawSnapshotLoad(RawSnapshotState.ready,f.input(id))),queue:q);

  final reuploadScope = ShareUploadScope(
    projectNamespace: 'test-ns',
    ownerId: '33333333-3333-4333-8333-333333333333',
    datasetKey: 'a' * 64,
    localDatasetId: 'local-1',
    consentGrantId: 'grant-1',
  );
  const reuploadContext = <String, Object?>{
    'connection_id': 'conn-1',
    'writer_epoch': 1,
  };

  test('B UI refresh fallback must keep a block when complete snapshot is unavailable', () async {
    await gate.accept({'account_upload':blocked()},OwnershipControlSource.status);
    // Exact fallback branch used by OwnershipUploadCardHost._refresh (and
    // _summary's summary-null status branch); source verified separately.
    await gate.acceptStatus({'account_upload':c.allowedCtl('9')}, () async => null);
    print('B blocked=${(await gate.read())!.blocked} snapshot=${await gate.readSnapshot()}');
    expect((await gate.read())!.blocked,isTrue);
  });

  test('C exclusion applies to durable pending batch, not just fresh inputs', () async {
    final state=f.Memory(),api=f.Api()..lose=true;
    var rules=const OwnershipLocalRules({},{});
    await expectLater(lane(state,api,rules:()async=>rules).run(inputs:[f.input('r')],version:'2.7.0',trigger:'recovery',datasetKey:'a'*64),throwsA(isA<TimeoutException>()));
    expect(api.sent,hasLength(1)); expect(await state.entries('batch:'),isNotEmpty);
    rules=OwnershipLocalRules({v3SourceKey('r')},const {});
    await lane(state,api,rules:()async=>rules).run(inputs:[],version:'2.7.0',trigger:'recovery',datasetKey:'a'*64);
    print('C rawPOSTs=${api.sent.length}');
    expect(api.sent,hasLength(1),reason:'no resend of a now-excluded stored batch');
  });

  test('D revision floor survives ordinary queue observation selector', () async {
    final q=V3SourceQueue(store.db,'scope',current:(_)async=>true);await q.initialize();
    final d=await drain(q); expect(d.observations,hasLength(1));
    final state=SqlV3State(store.db,'sql-floor');await state.initialize();final api=f.Api();
    await lane(state,api,rules:()async=>OwnershipLocalRules(const {},{v3SourceKey('r'):OwnershipOwedReupload(BigInt.from(5),'req:1')})).run(inputs:d.inputs,observations:d.observations,version:'2.7.0',trigger:'recovery',datasetKey:'a'*64);
    final revisions=[for(final b in api.sent) for(final e in b['events'] as List) (e as Map)['source_revision']];
    print('D sourceRevisions=$revisions');
    expect(revisions,[5]);
  });

  test('E owed reupload cannot settle solely from a historical success ACK', () async {
    final state=SqlV3State(store.db,'sql-reupload');await state.initialize();final api=f.Api();
    await lane(state,api).run(inputs:[f.input('r')],version:'2.7.0',trigger:'manual',datasetKey:'a'*64);
    expect(api.sent,hasLength(1));
    await gate.acceptSnapshot(snapshot(excluded:false,requiredRevision:'1'));
    final q=V3SourceQueue(store.db,'scope',current:(_)async=>true);await q.initialize();
    expect(await requeueOwnershipReuploads(gate:gate,queue:q,db:store.db,scope:reuploadScope,fingerprint:'fp-1',context:reuploadContext),1);
    final d=await drain(q);
    final result=await lane(state,api,rules:gate.localRules).run(inputs:d.inputs,observations:d.observations,version:'2.7.0',trigger:'recovery',datasetKey:'a'*64);
    final settled=await q.acknowledgeSettlements(result.settlements,state:state);
    final queueRows=await store.db.query('v3_source_queue',columns:['delivery']);
    print('E rawPOSTs=${api.sent.length} result=$result pendingRequirements=${(await gate.pendingReuploads()).length} settled=$settled queue=$queueRows');
    expect(api.sent,hasLength(2),reason:'server asked for missing raw; a prior ACK does not supply it again');
  });

  test('F control change on later snapshot page must not unlock from first allowed page', () async {
    await gate.accept({'account_upload':blocked()},OwnershipControlSource.status);
    var calls=0;
    final re=[for(var i=1;i<=101;i++) {...c.reJson('66666666-6666-4666-8666-${i.toString().padLeft(12,'0')}'),'report_ref':c.refJson(v3SourceKey('control-report-$i'))}];
    // Exactly the production limit=100 / server continuation rule. The
    // control changes independently of the two lists between the two pages.
    final pages=[c.page(account:c.allowedCtl('9'),ex:[c.exJson(c.e1)],re:re.take(100).toList(),nextEx:c.e1,nextRe:re[99]['reupload_id'] as String),c.page(account:{...blocked(),'revision':'10'},re:[re.last])];
    File('/dev/null').writeAsStringSync(jsonEncode(pages));
    final snap=await OwnershipSnapshotCollector(({required snapshotRevision,required afterExclusionId,required afterReuploadId})async=>OwnershipStatusPage.parse(pages[calls++])).collect();
    expect(snap,isNotNull);
    await gate.acceptStatus({'account_upload':c.allowedCtl('9')},()async=>snap);
    print('F pages=$calls applied=${(await gate.read())!.toJson()}');
    expect((await gate.read())!.blocked,isTrue);
  });

  test('G product requeue must read reports from the personal DB, not community.db', ()async{
    await gate.acceptSnapshot(snapshot(excluded:false,requiredRevision:'5'));
    final personal=await databaseFactoryFfi.openDatabase('${dir.path}/personal.db');
    addTearDown(personal.close);
    await personal.execute('CREATE TABLE reports(ID TEXT PRIMARY KEY)'); await personal.insert('reports',{'ID':'r'});
    await store.db.execute('DROP TABLE reports');
    final q=V3SourceQueue(store.db,'scope',current:(_)async=>true);await q.initialize();
    // Exact DB argument passed in V3AppRuntime.upload; its V3StoredSource
    // correctly reads LocalDbService.db instead, so these DBs are separate.
    final source=V3StoredSource(db:personal,current:()async=>true);
    expect(await requeueOwnershipReuploads(gate:gate,queue:q,db:source.db,scope:reuploadScope,fingerprint:'fp-1',context:reuploadContext),1);
  });

  test('H default ordinary lane must use the snapshot on its actual HTTP ownership gate', ()async{
    await gate.acceptSnapshot(snapshot());
    expect(OwnershipUploadGate.forCurrentUnit(),isNull,reason:'ordinary upload is not an M1f prepared unit');
    final peer=f.Api(); final routes=<String>[];
    final transport=V3Http(origin:'https://own.invalid',publicKey:'public',client:MockClient((req)async{
      routes.add(req.url.path);
      final route=req.url.path.split('/functions/v1/').last;
      Map<String,Object?> body=jsonDecode(utf8.decode(req.headers['content-encoding']=='gzip'?gzip.decode(req.bodyBytes):req.bodyBytes));
      final value=route=='community-account/status'?{'account_upload':c.allowedCtl('9')}:route.endsWith('ownership-status')?c.page(ex:[c.exJson(c.e1,v3SourceKey('r'))]):await peer.post(route,body,compressed:route=='community-ingest-v3');
      return http.Response(jsonEncode(value),200);
    }),token:({rejected})async=>'synthetic',current:()async=>true)..ownershipGate=gate;
    final normal=V3Upload(runId:()async=>'11111111-1111-4111-8111-111111111111',state:f.Memory(),api:transport,session:()async=>f.issued(),sequence:(_)async=>1,sign:(_)async=>Uint8List.fromList([0x30,6,2,1,1,2,1,1]),current:()async=>true);
    await normal.run(inputs:[f.input('r')],version:'2.7.0',trigger:'manual',datasetKey:'a'*64);
    print('H ownSnapshotKeys=${await gate.excludedSourceKeys()} rawPOSTs=${peer.sent.length} routes=$routes');
    expect(peer.sent,isEmpty);
  });

  test('I one exhausted list must not restart while the other list has another page', ()async{
    final ex=c.exJson(c.e1,v3SourceKey('one-excluded'));
    final re=[for(var i=1;i<=201;i++) {...c.reJson('66666666-6666-4666-8666-${i.toString().padLeft(12,'0')}'),'report_ref':c.refJson(v3SourceKey('report-$i'))}];
    final requests=<List<String?>>[],pages=<Map<String,Object?>>[];
    final snap=await OwnershipSnapshotCollector(({required snapshotRevision,required afterExclusionId,required afterReuploadId})async{
      requests.add([snapshotRevision,afterExclusionId,afterReuploadId]);
      final start=afterReuploadId==null?0:re.indexWhere((r)=>r['reupload_id']==afterReuploadId)+1;
      final chunk=re.skip(start).take(100).toList();
      final more=start+chunk.length<re.length;
      // Exact cursor rule in server 91207879 SQL: while EITHER list has more,
      // return each list's last row id or its incoming cursor, even if that
      // list is exhausted. One cursor can stay put while the other advances.
      final p=c.page(ex:afterExclusionId==null?[ex]:[],re:chunk,nextEx:more?c.e1:null,nextRe:more?chunk.last['reupload_id'] as String:null);
      pages.add(p);return OwnershipStatusPage.parse(p);
    }).collect();
    File('/dev/null').writeAsStringSync(jsonEncode(pages));
    print('I requests=$requests collected=${snap?.reuploads.length}');
    expect(snap,isNotNull,reason:'1 exclusion and 201 reuploads need three server-compatible keyset pages');
  });

  test('delta positive control: direct ordinary input creates a fresh event once per owed token', ()async{
    final state=f.Memory(),api=f.Api();var seq=0;
    var rules=const OwnershipLocalRules({},{});
    V3Upload direct()=>V3Upload(runId:()async=>'11111111-1111-4111-8111-111111111111',state:state,api:api,session:()async=>f.issued(),sequence:(_)async=>++seq,sign:(_)async=>Uint8List.fromList([0x30,6,2,1,1,2,1,1]),current:()async=>true,ownershipRules:()async=>rules);
    Future<void> send()=>direct().run(inputs:[f.input('r')],version:'2.7.0',trigger:'manual',datasetKey:'a'*64);
    await send();rules=OwnershipLocalRules(const {},{v3SourceKey('r'):OwnershipOwedReupload(BigInt.one,'req:1')});await send();await send();
    expect(api.sent,hasLength(2));expect((api.sent[0]['events'] as List).single['event_id'],isNot((api.sent[1]['events'] as List).single['event_id']));expect(api.sent.map((r)=>r['sequence']),[1,2]);
    print('DELTA direct input fresh IDs and sequence OK, SQL observation E remains separate');
  });

  test('J rules refreshed by the unlocking status must apply before this same raw send', ()async{
    await gate.acceptSnapshot(snapshot(control:'6',excluded:false));
    await gate.accept({'account_upload':blocked()},OwnershipControlSource.status);
    final peer=f.Api();
    final transport=V3Http(origin:'https://own.invalid',publicKey:'public',client:MockClient((req)async{
      final route=req.url.path.split('/functions/v1/').last;
      Map<String,Object?> body=jsonDecode(utf8.decode(req.headers['content-encoding']=='gzip'?gzip.decode(req.bodyBytes):req.bodyBytes));
      final value=route=='community-account/status'?{'account_upload':c.allowedCtl('9')}:route.endsWith('ownership-status')?c.page(account:c.allowedCtl('9'),ex:[c.exJson(c.e1,v3SourceKey('r'))]):await peer.post(route,body,compressed:route=='community-ingest-v3');
      return http.Response(jsonEncode(value),200);
    }),token:({rejected})async=>'synthetic',current:()async=>true)..ownershipGate=gate;
    final normal=V3Upload(runId:()async=>'11111111-1111-4111-8111-111111111111',state:f.Memory(),api:transport,session:()async=>f.issued(),sequence:(_)async=>1,sign:(_)async=>Uint8List.fromList([0x30,6,2,1,1,2,1,1]),current:()async=>true,ownershipRules:gate.localRules);
    await normal.run(inputs:[f.input('r')],version:'2.7.0',trigger:'manual',datasetKey:'a'*64);
    print('J blocked=${(await gate.read())!.blocked} ownSnapshotKeys=${await gate.excludedSourceKeys()} rawPOSTs=${peer.sent.length}');
    expect(peer.sent,isEmpty,reason:'the complete new snapshot excludes r before this upload');
  });

  for(final retry in [false,true]) {
    test('R2 exclusion accepted during ${retry?'401 refresh':'token wait'} must hold the next raw send', ()async{
      await gate.acceptSnapshot(snapshot(excluded:false));
      final seed=f.Api();await lane(f.Memory(),seed).run(inputs:[f.input('r')],version:'2.7.0',trigger:'manual',datasetKey:'a'*64);
      final tokenEntered=Completer<void>(),release=Completer<void>();
      var tokenCalls=0,rawSends=0,excluded=false;
      final transport=V3Http(origin:'https://r2.invalid',publicKey:'public',client:MockClient((req)async{
        if(req.url.path.endsWith('/community-account/status'))return http.Response(jsonEncode({'account_upload':c.allowedCtl('9')}),200);
        if(req.url.path.endsWith('/ownership-status'))return http.Response(jsonEncode(c.page(rev:excluded?'2':'1',account:c.allowedCtl('9'),ex:excluded?[c.exJson(c.e1,v3SourceKey('r'))]:[])),200);
        rawSends++;
        if(retry && rawSends==1)return http.Response(jsonEncode({'error':{'code':'auth_required'}}),401);
        return http.Response('{}',200);
      }),token:({rejected})async{
        tokenCalls++;
        if(tokenCalls==(retry?3:2)){tokenEntered.complete();await release.future;}
        if(retry && tokenCalls==3) expect(rejected,'synthetic-2');
        return 'synthetic-$tokenCalls';
      },current:()async=>true)..ownershipGate=gate;
      final sending=transport.post('community-ingest-v3',{...seed.sent.single,'account_control_revision':'9'},compressed:true);
      await tokenEntered.future.timeout(const Duration(seconds:10));
      excluded=true;
      expect(await gate.acceptSnapshot(OwnershipSnapshot('2',c.allowedCtl('9'),[OwnershipExclusion.parse(c.exJson(c.e1,v3SourceKey('r')))],[])),isTrue);
      release.complete();
      try {await sending;}on V3Failure catch(e){expect(e.code,'ownership_blocked');}
      print('R2 retry=$retry tokenCalls=$tokenCalls localExclusions=${await gate.excludedSourceKeys()} rawSends=$rawSends');
      expect(rawSends,retry?1:0,reason:'the exclusion was already locally committed before the next client.send');
    });
  }

  test('ACR status-only control must not become a signing revision without an applied snapshot', ()async{
    await gate.accept({'account_upload':c.allowedCtl('12')},OwnershipControlSource.status);
    expect(await gate.readSnapshot(),isNull);
    Object? error;String? value;
    try{value=await gate.signingRevision();}catch(e){error=e;}
    print('ACR SOURCE: snapshot=null statusControl=12 signingValue=$value error=$error');
    expect(error,isNull);expect(value,isNull,reason:'D90 bans using the status/error number before a complete snapshot is applied: hold = null');
  });

  test('ACR snapshot failure must not fabricate zero and sign a new request', ()async{
    final peer=f.Api();var signs=0;final signed=<Object?>[];
    final api=V3Http(origin:'https://acr.invalid',publicKey:'public',client:MockClient((req)async{
      final route=req.url.path.split('/functions/v1/').last;
      final body=(jsonDecode(utf8.decode(req.headers['content-encoding']=='gzip'?gzip.decode(req.bodyBytes):req.bodyBytes)) as Map).cast<String,Object?>();
      if(route=='community-account/status')return http.Response(jsonEncode({'account_upload':c.allowedCtl('0')}),200);
      if(route.endsWith('ownership-status'))return http.Response(jsonEncode({'error':{'code':'server_unavailable','retryable':true}}),503);
      return http.Response(jsonEncode(await peer.post(route,body,compressed:route=='community-ingest-v3')),200);
    }),token:({rejected})async=>'synthetic',current:()async=>true)..ownershipGate=gate;
    final upload=V3Upload(runId:()async=>'11111111-1111-4111-8111-111111111111',state:f.Memory(),api:api,session:()async=>f.issued(),sequence:(_)async=>1,sign:(b)async{signs++;signed.add(jsonDecode(utf8.decode(b))['body']['account_control_revision']);return Uint8List.fromList([0x30,6,2,1,1,2,1,1]);},current:()async=>true);
    try{await upload.run(inputs:[f.input('r')],version:'2.7.0',trigger:'manual',datasetKey:'a'*64);}on V3Failure{}
    print('ACR ZERO: snapshot=${await gate.readSnapshot()} signingValues=$signed rawPOSTs=${peer.sent.length}');
    expect(signs,0,reason:'zero must be explicitly obtained in an authenticated complete snapshot, not guessed');
  });

  test('ACR authenticated status control must not substitute for an applied snapshot', ()async{
    final peer=f.Api();var signs=0;final signed=<Object?>[];
    final api=V3Http(origin:'https://acr.invalid',publicKey:'public',client:MockClient((req)async{
      final route=req.url.path.split('/functions/v1/').last;
      final body=(jsonDecode(utf8.decode(req.headers['content-encoding']=='gzip'?gzip.decode(req.bodyBytes):req.bodyBytes)) as Map).cast<String,Object?>();
      if(route=='community-account/status')return http.Response(jsonEncode({'account_upload':c.allowedCtl('12')}),200);
      if(route.endsWith('ownership-status'))return http.Response(jsonEncode({'error':{'code':'server_unavailable','retryable':true}}),503);
      return http.Response(jsonEncode(await peer.post(route,body,compressed:route=='community-ingest-v3')),200);
    }),token:({rejected})async=>'synthetic',current:()async=>true)..ownershipGate=gate;
    await api.checkOwnership({});
    final upload=V3Upload(runId:()async=>'11111111-1111-4111-8111-111111111111',state:f.Memory(),api:api,session:()async=>f.issued(),sequence:(_)async=>1,sign:(b)async{signs++;signed.add(jsonDecode(utf8.decode(b))['body']['account_control_revision']);return Uint8List.fromList([0x30,6,2,1,1,2,1,1]);},current:()async=>true);
    try{await upload.run(inputs:[f.input('r')],version:'2.7.0',trigger:'manual',datasetKey:'a'*64);}on V3Failure{}
    print('ACR AUTHENTICATED STATUS: snapshot=${await gate.readSnapshot()} signingValues=$signed rawPOSTs=${peer.sent.length}');
    expect(signs,0,reason:'zero must be explicitly obtained in an authenticated complete snapshot, not guessed');
  });

  test('ACR failed forced refresh must not keep creating fresh stale signed envelopes', ()async{
    var now=DateTime.utc(2026,10,28,0,5),seq=0,signs=0,snapshotCalls=0;
    gate=(await OwnershipUploadGate.forStore(store,readIdentity:()async=>identity,clock:()=>now))!;
    await gate.acceptSnapshot(snapshot(excluded:false));
    final sent=<Map<String,Object?>>[];
    final api=V3Http(origin:'https://acr.invalid',publicKey:'public',client:MockClient((req)async{
      final route=req.url.path.split('/functions/v1/').last;
      final body=(jsonDecode(utf8.decode(req.headers['content-encoding']=='gzip'?gzip.decode(req.bodyBytes):req.bodyBytes)) as Map).cast<String,Object?>();
      if(route=='community-account/status')return http.Response(jsonEncode({'account_upload':c.allowedCtl('12')}),200);
      if(route.endsWith('ownership-status')){snapshotCalls++;return http.Response(jsonEncode({'error':{'code':'server_unavailable','retryable':true}}),503);}
      if(route=='community-ingest-v3'){sent.add(body);return http.Response(jsonEncode({'error':{'code':'ownership_refresh_required','request_id':body['request_id']},'account_upload':c.allowedCtl('12')}),403);}
      throw StateError('unexpected $route');
    }),token:({rejected})async=>'synthetic',current:()async=>true)..ownershipGate=gate;
    final state=SqlV3State(store.db,'acr-loop');await state.initialize();
    for(var i=0;i<3;i++){
      final upload=V3Upload(runId:()async=>'11111111-1111-4111-8111-111111111111',state:state,api:api,session:()async=>f.issued(),sequence:(_)async=>++seq,sign:(_)async{signs++;return Uint8List.fromList([0x30,6,2,1,1,2,1,1]);},current:()async=>true,now:()=>now);
      try{await upload.run(inputs:[f.input('r')],version:'2.7.0',trigger:'manual',datasetKey:'a'*64);}on V3Failure{}
      now=now.add(const Duration(minutes:2));
    }
    final values=sent.map((b)=>b['account_control_revision']).toList();
    print('ACR LOOP: signingCount=$signs snapshotCalls=$snapshotCalls acr=$values requestIds=${sent.map((b)=>b['request_id']).toList()} eventIds=${sent.map((b)=>(b['events'] as List).single['event_id']).toList()}');
    File('/dev/null').writeAsStringSync(jsonEncode(sent));
    expect(signs,1,reason:'after stale rejection, failed snapshot refresh must hold rather than indefinitely re-sign old revision');
  });

  for(final change in ['owner','login','db']) {
    test('positive guard: late $change snapshot is rejected with no meta change', ()async{
      await gate.accept({'account_upload':blocked()},OwnershipControlSource.status);
      final before=await store.db.query('meta');
      final started=Completer<void>(),release=Completer<void>();
      final apply=gate.acceptStatus({'account_upload':c.allowedCtl('9')},()async{started.complete();await release.future;return snapshot();});
      await started.future;
      if(change=='db') {await store.setMeta('db_incarnation','replacement');}
      else {identity=auth.AuthSessionIdentity(owner:change=='owner'?'other':'33333333-3333-4333-8333-333333333333',loginInstance:'different');await store.db.update('auth_authority',{'owner_id':identity.owner,'login_instance':identity.loginInstance,'auth_generation':2},where:'id=1');}
      release.complete();expect(await apply,isFalse);
      final rows=await store.db.query('meta',where:'key=?',whereArgs:[gate.key]);
      expect(rows.single['value'],before.singleWhere((r)=>r['key']==gate.key)['value']);
    });
  }
}
