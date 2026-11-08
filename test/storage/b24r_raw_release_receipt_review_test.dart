// Reviewer(sol) b24-62b8e296 P2 evidence test, brought in unchanged (source: .team/reviews/b24-62b8e296-evidence/raw_release_receipt_review_test.dart).
// Reviewer: a supported native release failure must not erase a real raw worker's close receipt.
// ignore_for_file: implementation_imports, depend_on_referenced_packages, avoid_print
import 'dart:io';
import 'package:flutter/services.dart';import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/mixin/factory.dart' show SqfliteInvokeHandler;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate,srSelfCleanupOnCreatorExit;
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/file_storage.dart';import 'package:safetyreport/services/orphan_db_recovery.dart';import 'package:safetyreport/services/plate_group_sql.dart';
void main(){TestWidgetsFlutterBinding.ensureInitialized();
 test('review native release failure keeps the raw terminal receipt',()async{
  final root=await Directory.systemTemp.createTemp('b24-release-');final path='${root.path}/standalone_reports.db';
  final db=sqlite.sqlite3.open(path);db.execute('CREATE TABLE t(v)');db.close();
  bool held=false;Map? registration;Object? failure;
  DatabaseStorage.debugNativeBridge=true;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(DatabaseStorage.channel,(c)async{
   switch(c.method){case 'dbResolve':return {'path':path,'family':path};
    case 'dbConnect':held=true;registration=Map.from(c.arguments as Map);return 'c';
    case 'dbCheck':case 'dbTag':return null;case 'dbWrite':return 'w';
    case 'dbRelease':if((c.arguments as Map)['token']=='w')throw PlatformException(code:'FILE_STORAGE');held=false;return null;
    default:throw StateError('unexpected ${c.method}');}
  });
  sqfliteFfiInit();srSelfCleanupOnCreatorExit=true;
  final f=createDatabaseFactoryFfi(isolatePortServer:OwnerHelperPortServer('review-release-failure'));
  await (f as SqfliteInvokeHandler).invokeMethod<dynamic>('srRawStats');
  try{
   try{await PlateGroupSql.selectAsync(path,'SELECT 1 AS n');}catch(e){failure=e;}
   final settled=await SqfliteIsolate(sendPort:OwnerHelperPortServer.currentPort!).handle(FfiMethodCall('srRawSettle',{'workerIds':[registration!['workerId']]})) as Map;
   final state=(settled['status'] as Map)['${registration!['workerId']}'];
   print('REVIEW release failure receipt: held=$held failure=$failure workerState=$state');
   expect(held,isTrue);expect(failure,isA<PlatformException>());
   expect(['closed','exited'].contains(state),isTrue,reason:'srRawForget must not destroy the only worker evidence while native protection remains held');
  }finally{DatabaseStorage.debugNativeBridge=false;TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(DatabaseStorage.channel,null);await root.delete(recursive:true);}
 });
}
