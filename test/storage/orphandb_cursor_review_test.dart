// ignore_for_file: avoid_print, annotate_overrides, implementation_imports, depend_on_referenced_packages, curly_braces_in_flow_control_structures, unnecessary_underscores
// Reviewer(sol) orphandb-c202d49b evidence, brought in as a regression test.
// Adaptation: the fake source reports the unfinished cursor as native DatabaseBridge.detachedOwners now does
// (cursor guards are tagged), so reclaim must cancel it before the helper close ACK. Assertions unchanged.
import '../support/open_fd_probe.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqflite_common/src/mixin/factory.dart' show SqfliteInvokeHandler;
import 'package:safetyreport/services/orphan_db_recovery.dart';
class Source implements OrphanLeaseSource {
 Source(this.owner,this.id,this.cursor);final String owner;final int id;final Object? cursor;int releases=0;
 Future<List<Map<String,Object?>>> detachedOwners(String _) async=>[{'owner':owner,'handles':[id],'cursors':[{'handle':id,'cursor':cursor}],'provable':true}];
 Future<int> releaseDetached(String _,String __) async{releases++;return 2;}
}
List<String> fds(String path){
  if (Platform.isMacOS) { return OpenFdProbe.family(path); }
 final out=<String>[];
 for(final e in Directory('/proc/self/fd').listSync(followLinks:false)){
  try{final t=Link(e.path).targetSync();if(t==path||t=='$path-wal'||t=='$path-shm')out.add(t);}catch(_){}
 }
 return out;
}
void main(){
 TestWidgetsFlutterBinding.ensureInitialized();
 test('helper close ACK must really close SQLite even when a paged cursor is unfinished',() async{
  final root=await Directory.systemTemp.createTemp('orphan-cursor-review-');
  final path='${root.path}/standalone_reports.db';const owner='review-cursor';
  final factory=createDatabaseFactoryFfi(isolatePortServer:OwnerHelperPortServer(owner));
  final db=await factory.openDatabase(path);
  await db.rawQuery('PRAGMA journal_mode=WAL');
  await db.execute('CREATE TABLE t(v INTEGER)');await db.execute('INSERT INTO t VALUES(1),(2)');
  final id=(db as SqfliteDatabase).id!;final port=factory as SqfliteInvokeHandler;
  final page=await port.invokeMethod<dynamic>('query',{'id':id,'sql':'SELECT v FROM t','arguments':<Object>[],'cursorPageSize':1}) as Map;
  final cursor=page['cursorId'];expect(cursor,isNotNull);
  final source=Source(owner,id,cursor),original=OrphanDbRecovery.source;
  OrphanDbRecovery.source=source;
  try {
   final before=fds(path).length;
   expect(await OrphanDbRecovery.reclaim(path),isTrue);
   final after=fds(path).length;
   print('REPRO cursor: fd before=$before, after helper close ACK=$after, native release calls=${source.releases}');
   expect(after,0,reason:'sqlite3_close_v2 can defer physical closure until the unfinished cursor statement is finalized');
  }finally{
   OrphanDbRecovery.source=original;
   try{await port.invokeMethod<dynamic>('queryCursorNext',{'id':id,'cursorId':cursor,'cancel':true});}catch(_){}
   print('REPRO cursor: fd after explicit cursor cancel=${fds(path).length}');
   try{await db.close();}catch(_){}await root.delete(recursive:true);
  }
 });
}
