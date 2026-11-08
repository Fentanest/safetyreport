// Reviewer(sol) b24-62b8e296 P2 evidence test, brought in unchanged (source: .team/reviews/b24-62b8e296-evidence/observer_bootstrap_review_test.dart).
// Reviewer fault injection: an available observer rejects the helper watch confirmation.
// ignore_for_file: implementation_imports, depend_on_referenced_packages, avoid_print
import 'dart:io';import 'dart:isolate';import 'dart:ui' show IsolateNameServer;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate,srSelfCleanupOnCreatorExit;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:safetyreport/services/orphan_db_recovery.dart';
void main(){TestWidgetsFlutterBinding.ensureInitialized();
 test('review no first open after outside observer watch rejection',()async{
  final root=await Directory.systemTemp.createTemp('b24-watch-');final requests=ReceivePort();var rejected=false;
  expect(IsolateNameServer.lookupPortByName(HelperExitObserver.portName),isNull);
  IsolateNameServer.registerPortWithName(requests.sendPort,HelperExitObserver.portName);
  requests.listen((m){if(m is! List)return;switch(m[0]){
   case 'ping':(m[1] as SendPort).send(true);
   case 'watch':rejected=true;(m[3] as SendPort).send(false);
   case 'prepare':(m[3] as SendPort).send(true);
  }});
  srSelfCleanupOnCreatorExit=true;sqfliteFfiInit();final f=createDatabaseFactoryFfi(isolatePortServer:OwnerHelperPortServer('review-watch-rejected'));
  Database? db;Object? error;
  try{try{db=await f.openDatabase('${root.path}/a.db');}catch(e){error=e;}
   print('REVIEW outside watch rejected: rejected=$rejected opened=${db!=null} error=$error');
   expect(rejected,isTrue);expect(db,isNull,reason:'P10 contract 1 requires the outside helper watch confirmation before any first resource is granted');
  }finally{
   await db?.close();final p=OrphanDbRecovery.lookupHelper('review-watch-rejected');
   if(p!=null){final c=await SqfliteIsolate(sendPort:p).handle(const FfiMethodCall('srControl')) as List;final done=ReceivePort();final iso=Isolate(c[0] as SendPort,terminateCapability:c[1] as Capability);iso.addOnExitListener(done.sendPort);iso.kill(priority:Isolate.beforeNextEvent);await done.first.timeout(const Duration(seconds:3));done.close();}
   IsolateNameServer.removePortNameMapping('${sqliteHelperPortPrefix}review-watch-rejected');IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);requests.close();await root.delete(recursive:true);
  }
 });
}
