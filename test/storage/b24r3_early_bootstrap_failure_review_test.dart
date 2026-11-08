// Reviewer(sol) b24 재검수 50b3b8dc P2 evidence test, brought in unchanged (source: .team/reviews/b24-50b3b8dc-evidence/early_bootstrap_failure_review_test.dart).
// Reviewer(sol) b24-62b8e296 P2 evidence test, brought in unchanged (source: .team/reviews/b24-62b8e296-evidence/cold_ordinary_guard_review_test.dart).
// Reviewer: exact install -> first LocalDbService.db sequence, without an unrelated warm-up DB.
// ignore_for_file: implementation_imports, depend_on_referenced_packages, avoid_print
import 'dart:async';import 'dart:io';
import 'package:flutter/services.dart';import 'package:flutter_test/flutter_test.dart';import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/bundled_sqlite.dart';import 'package:safetyreport/services/file_storage.dart';import 'package:safetyreport/services/local_db_service.dart';import 'package:safetyreport/services/orphan_db_recovery.dart';
import '../community/fake_account.dart';
class _Paths implements DatabaseFactory{_Paths(this.path);final String path;@override Future<String> getDatabasesPath()async=>path;@override dynamic noSuchMethod(Invocation i)=>super.noSuchMethod(i);}
void main(){TestWidgetsFlutterBinding.ensureInitialized();
 test('review helper bootstrap failure before observer callback never grants an ordinary guard',()async{
  final root=await Directory.systemTemp.createTemp('b24-cold-');SharedPreferences.setMockInitialValues({});setUpSecureStorage();
  DatabaseStorage.debugNativeBridge=true;final seen=Completer<Map>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(DatabaseStorage.channel,(c)async{
   switch(c.method){case 'dbResolve':final p=(c.arguments as Map)['path'] as String;return {'path':p,'family':p};
    case 'dbConnect':if(!seen.isCompleted)seen.complete(Map.from(c.arguments as Map));throw PlatformException(code:'REVIEW_STOP');
    case 'dbDrain':throw PlatformException(code:'REVIEW_STOP');
    case 'dbRelease':case 'dbTag':return null;default:throw StateError('unexpected ${c.method}');}
  });
  await BundledSqlite.install(platformFactory:_Paths(root.path),bundledFactory:createDatabaseFactoryFfi(ffiInit:_failedHelperInit,isolatePortServer:OwnerHelperPortServer('review-cold')));
  final operation=LocalDbService.db.then<void>((db)async{await db.close();},onError:(Object _){});
  try{await operation.timeout(const Duration(seconds:4));
   print('REVIEW failed helper creation: ordinaryGuardRequested=${seen.isCompleted} helperPresent=${OwnerHelperPortServer.currentPort!=null}');
   expect(seen.isCompleted,isFalse,reason:'an owner helper failed before its observer callback: no unreserved ordinary guard may be requested');
  }finally{DatabaseStorage.debugNativeBridge=false;TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(DatabaseStorage.channel,null);await LocalDbService.closeDb();await root.delete(recursive:true);}
 });
}

void _failedHelperInit(){throw StateError("review injected helper bootstrap failure before watch callback");}
