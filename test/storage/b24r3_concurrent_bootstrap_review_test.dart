// Reviewer(sol) b24 재검수 50b3b8dc P2 evidence test, brought in unchanged (source: .team/reviews/b24-50b3b8dc-evidence/concurrent_bootstrap_review_test.dart).
// ignore_for_file: unused_import, unused_local_variable
// Reviewer: actual owned helper + product query while the outside watch acknowledgement is pending.
// ignore_for_file: implementation_imports, depend_on_referenced_packages, avoid_print
import 'dart:async';import 'dart:io';import 'dart:isolate';import 'dart:ui' show IsolateNameServer;
import 'package:flutter/services.dart';import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate,srSelfCleanupOnCreatorExit;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/file_storage.dart';import 'package:safetyreport/services/orphan_db_recovery.dart';import 'package:safetyreport/services/plate_group_sql.dart';
void main(){TestWidgetsFlutterBinding.ensureInitialized();
 test('review concurrent users await the outside watch before first raw execution',()async{
  final root=await Directory.systemTemp.createTemp('b24-bootstrap-race-');final path='${root.path}/standalone_reports.db';
  final db=sqlite.sqlite3.open(path);db.execute('CREATE TABLE t(v)');db.close();
  final observer=ReceivePort();final watchRequested=Completer<void>();SendPort? watchReply;var confirmed=false;
  expect(IsolateNameServer.lookupPortByName(HelperExitObserver.portName),isNull);
  IsolateNameServer.registerPortWithName(observer.sendPort,HelperExitObserver.portName);
  observer.listen((m){if(m is! List)return;switch(m[0]){case 'ping':(m[1] as SendPort).send(true);case 'watch':watchReply=m[3] as SendPort;if(!watchRequested.isCompleted)watchRequested.complete();case 'prepare':(m[3] as SendPort).send(true);}});
  DatabaseStorage.debugNativeBridge=true;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(DatabaseStorage.channel,(c)async{
   switch(c.method){case 'dbResolve':return {'path':path,'family':path};case 'dbConnect':return 'c';case 'dbWrite':return 'w';case 'dbTag':case 'dbCheck':case 'dbRelease':return null;default:throw StateError('unexpected ${c.method}');}
  });
  srSelfCleanupOnCreatorExit=true;sqfliteFfiInit();final f=createDatabaseFactoryFfi(isolatePortServer:OwnerHelperPortServer('review-bootstrap-race'));
  final boot=f.databaseExists(path);
  try{
   await watchRequested.future.timeout(const Duration(seconds:3));
   var ensured=false,answered=false;
   final work=()async{final h=await OwnerHelperPortServer.ensureCurrent(f,path);ensured=h!=null;final rows=await PlateGroupSql.selectAsync(path,'SELECT 1 AS n');answered=true;return rows;}();
   await Future<void>.delayed(const Duration(milliseconds:100));
   final earlyEnsure=ensured,earlyAnswer=answered;
   confirmed=true;watchReply?.send(true);await boot;final rows=await work;
   print('REVIEW bootstrap in flight: ensuredBeforeWatch=$earlyEnsure answeredBeforeWatch=$earlyAnswer rowsAfterConfirm=$rows');
   expect(earlyEnsure,isFalse,reason:'ensureCurrent must await the outside watch even while a current port is already published');
   expect(earlyAnswer,isFalse,reason:'no raw work before the required outside watch confirmation');
  }finally{
   confirmed=true;watchReply?.send(true);await boot;
   final p=OwnerHelperPortServer.currentPort;if(p!=null){final c=await SqfliteIsolate(sendPort:p).handle(const FfiMethodCall('srControl')) as List;final done=ReceivePort();final iso=Isolate(c[0] as SendPort,terminateCapability:c[1] as Capability);iso.addOnExitListener(done.sendPort);iso.kill(priority:Isolate.beforeNextEvent);await done.first.timeout(const Duration(seconds:3));done.close();}
   IsolateNameServer.removePortNameMapping('${sqliteHelperPortPrefix}review-bootstrap-race');IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);observer.close();DatabaseStorage.debugNativeBridge=false;TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(DatabaseStorage.channel,null);await root.delete(recursive:true);
  }
 });
}
