// Reviewer(sol) notifbackoff-84a66082 test, brought in unchanged (source: .team/reviews/notifbackoff-84a66082-evidence/notif84_synthetic_banner_review_test.dart).
// ignore_for_file: avoid_print
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/cloud_delay_banner.dart';
import '../community/fake_account.dart';
const localProbeNotice='공유 동의 상태를 확인하고 있어요. 잠시 뒤 다시 확인해 주세요.';
class LocalProbePresentation extends CommunityGate {
 LocalProbePresentation():super(config:testAuthConfig(),auth:StubAuthService());
 @override GateState get state=>const GateState(state:'cloud_unavailable',canEnter:false);
 @override bool get writerConnectionDelayed=>false;
 @override String get notice=>localProbeNotice;
 @override Future<int> pendingUploads() async=>0;
}
void main(){
 TestWidgetsFlutterBinding.ensureInitialized();
 test('a single ordinary in-flight probe produces local checking reason, no HTTP failure',()async{
  setUpSecureStorage();SharedPreferences.setMockInitialValues({});
  final dir=await Directory.systemTemp.createTemp('notif84-probe-');
  final path='${dir.path}/community.db';
  final store=await CommunityStore.open(scopeRoot: '$path.scope', path:path,factory:databaseFactoryFfiNoIsolate);
  final cfg=testAuthConfig();final cloud=CloudAvailability(store,cfg.supabaseUrl);CloudAvailability.shared=cloud;
  var requests=0;
  final gate=CommunityGate(checkDataOwner:ownerOk,config:cfg,auth:StubAuthService()..setPhase(CommunityAccountPhase.connected),store:store,
   httpClient:MockClient((_)async{requests++;return http.Response('{}',200);}),configStatus:()=> 'ok',appMode:()=> 'standalone',officialAccountId:()async=>'official');
  try{
   expect(await store.acquireLease('${cloud.key}:probe','one-normal-probe',const Duration(seconds:45)),isTrue);
   await gate.refreshNow();await gate.persistForBackground();
   expect(requests,0);expect(gate.serverWaitActive,isFalse);expect(gate.state.state,'cloud_unavailable');expect(gate.writerConnectionDelayed,isFalse);expect(gate.notice,localProbeNotice);
   print('single probe HTTP=$requests notice=${gate.notice}');
  }finally{gate.dispose();CloudAvailability.shared=null;await CommunityStore.closeForTest(path);await dir.delete(recursive:true);}
 });
 testWidgets('the banner must present the gates local probe reason instead of a server failure',(tester)async{
  setUpSecureStorage();SharedPreferences.setMockInitialValues({});final gate=LocalProbePresentation();
  try{
   await tester.pumpWidget(MaterialApp(home:Scaffold(body:CloudDelayBanner(gate:gate))));await tester.pump();
   expect(find.textContaining('서버에 연결하지 못했어요'),findsNothing);
   expect(find.textContaining('공유 동의 상태를 확인하고 있어요'),findsOneWidget);
  }finally{await tester.pumpWidget(const SizedBox.shrink());gate.dispose();}
 });
}
