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
 test('review first ordinary activity is reserved before its native lease',()async{
  final root=await Directory.systemTemp.createTemp('b24-cold-');SharedPreferences.setMockInitialValues({});setUpSecureStorage();
  DatabaseStorage.debugNativeBridge=true;final seen=Completer<Map>(),abort=Completer<void>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(DatabaseStorage.channel,(c)async{
   switch(c.method){case 'dbResolve':final p=(c.arguments as Map)['path'] as String;return {'path':p,'family':p};
    case 'dbConnect':if(!seen.isCompleted)seen.complete(Map.from(c.arguments as Map));await abort.future;throw PlatformException(code:'REVIEW_STOP');
    case 'dbDrain':throw PlatformException(code:'REVIEW_STOP');
    case 'dbRelease':case 'dbTag':return null;default:throw StateError('unexpected ${c.method}');}
  });
  await BundledSqlite.install(platformFactory:_Paths(root.path),bundledFactory:createDatabaseFactoryFfi(isolatePortServer:OwnerHelperPortServer('review-cold')));
  final operation=LocalDbService.db.then<void>((db)async{await db.close();},onError:(Object _){});
  try{final args=await seen.future.timeout(const Duration(seconds:4));
   print('REVIEW cold ordinary native guard: helperPresent=${OwnerHelperPortServer.currentPort!=null} role=${args["role"]} hostPresent=${args["hostId"]!=null} reservation=${args["scopeReservation"]}');
   expect(args['role'],'activity');expect(args['hostId'],isNotNull);expect(args['scopeReservation'],isNotNull,reason:'a root that ends after native grants this first guard must not leave an unprovable activity');
  }finally{if(!abort.isCompleted)abort.complete();await operation;DatabaseStorage.debugNativeBridge=false;TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(DatabaseStorage.channel,null);await LocalDbService.closeDb();await root.delete(recursive:true);}
 });
}
