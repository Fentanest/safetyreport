// Reviewer(sol) b24-62b8e296 P2 evidence test, brought in unchanged (source: .team/reviews/b24-62b8e296-evidence/partial_release_review_test.dart).
// ignore_for_file: avoid_print
// B2-3 fix round 2 (Reviewer(sol) c781de7c P2): a held exchange whose recovery succeeded but whose release
// failed keeps its state; the next reclaim runs the scope again with the same tokens and reports success only
// after both leases are released. Native bridge branch against a mocked channel (DatabaseStorage.debugNativeBridge).
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
import 'package:safetyreport/services/local_database_exchange.dart';

class _Scope extends ReceiptLeaseSource implements ExchangeAdoptingSource {
  var adopted = 0;
  @override
  Future<List<Map<String, Object?>>> detachedOwners(String f) async =>
      adopted > 0
      ? []
      : [
          {
            'owner': 'old',
            'handles': <Object>[],
            'reservations': <Object>[],
            'exchange': true,
            'provable': false,
          },
        ];
  @override
  Future<int> releaseDetached(String o, String f) async =>
      throw UnsupportedError('receipt');
  @override
  Future<int> finish(
    ReclaimClaim c,
    String o,
    String f,
    String h,
    List<int> ids, {
    List<int> closedWorkers = const [],
    List<int> closedReservations = const [],
  }) async => 0;
  @override
  Future<Map<String, String>> adopt(ReclaimClaim c, String o, String f) async {
    adopted++;
    return {'drain': 'd', 'exchange': 'e'};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();


 test('review drain release failure retries after the exchange token is already gone',()async{
  final root=await Directory.systemTemp.createTemp('b24-partial-');final path='${root.path}/standalone_reports.db';
  final oldSource=OrphanDbRecovery.source,oldRecover=OrphanDbRecovery.recoverExchange,oldRun=OrphanDbRecovery.runAdopted;
  bool ePresent=true,dHeld=true,failDrain=true;final released=<String>[];
  DatabaseStorage.debugNativeBridge=true;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(DatabaseStorage.channel,(c)async{
   switch(c.method){case 'dbResolve':return {'path':path,'family':path};
    case 'dbCheck':if(!ePresent)throw PlatformException(code:'FILE_STORAGE',message:'database_lease_missing');return null;
    case 'dbRelease':final t=(c.arguments as Map)['token'];
     if(t=='e'){ePresent=false;released.add('e');}
     if(t=='d'){if(failDrain){failDrain=false;throw PlatformException(code:'FILE_STORAGE');}dHeld=false;released.add('d');}return null;
    default:throw StateError('unexpected ${c.method}');}
  });
  OrphanDbRecovery.source=_Scope();OrphanDbRecovery.sink=(_){};
  OrphanDbRecovery.recoverExchange=(f)=>LocalDatabaseExchange.recover(f);
  OrphanDbRecovery.runAdopted=(f,t,b)=>DatabaseStorage.withAdoptedExchange(f,t['drain']!,t['exchange']!,b);
  try{
   final first=await OrphanDbRecovery.reclaim(path);
   final second=await OrphanDbRecovery.reclaim(path);
   print('REVIEW partial scope release: first=$first second=$second ePresent=$ePresent drainHeld=$dHeld released=$released');
   expect(first,isFalse);expect(second,isTrue,reason:'the body already recovered; retry must finish the remaining drain, not check a consumed exchange forever');expect(dHeld,isFalse);
  }finally{
   // Contract fake only: restore a scope token so this test can retire its pending controller cleanly.
   if(dHeld){ePresent=true;failDrain=false;await OrphanDbRecovery.reclaim(path);}
   await Future<void>.delayed(Duration.zero);
   OrphanDbRecovery.source=oldSource;OrphanDbRecovery.recoverExchange=oldRecover;OrphanDbRecovery.runAdopted=oldRun;OrphanDbRecovery.sink=null;
   DatabaseStorage.debugNativeBridge=false;TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(DatabaseStorage.channel,null);await root.delete(recursive:true);
  }
 });
}
