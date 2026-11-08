// ignore_for_file: avoid_print, annotate_overrides, implementation_imports, depend_on_referenced_packages, curly_braces_in_flow_control_structures, unnecessary_underscores
// Reviewer(sol) orphandb-c202d49b evidence, brought in as a regression test.
// P1 activity / P2 per-family and process-wide reclaim.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:safetyreport/services/orphan_db_recovery.dart';

class Source implements OrphanLeaseSource {
  Source(this.row);final Map<String,Object?> row;final released=<String>[];
  Future<List<Map<String,Object?>>> detachedOwners(String _) async=>[row];
  Future<int> releaseDetached(String owner,String _) async{released.add(owner);return 1;}
}
class ProxySource implements OrphanLeaseSource {
  ProxySource(this.port);final SendPort port;
  Future<dynamic> rpc(List<Object?> args) async {
    final p=ReceivePort();port.send([p.sendPort,...args]);
    try{return await p.first;}finally{p.close();}
  }
  Future<List<Map<String,Object?>>> detachedOwners(String family) async {
    final rows=await rpc(['list',family]) as List;
    return [for(final row in rows) Map<String,Object?>.from(row as Map)];
  }
  Future<int> releaseDetached(String owner,String family) async=>await rpc(['release',owner,family]) as int;
}
Future<void> actor(List<Object> args) async {
  final start=ReceivePort();final reply=args[0] as SendPort;
  OrphanDbRecovery.source=ProxySource(args[1] as SendPort);
  reply.send(['ready',start.sendPort]);await start.first;start.close();
  final result=await OrphanDbRecovery.reclaim(args[2] as String);
  reply.send(['done',result]);
}
class FamilySource implements OrphanLeaseSource {
  FamilySource(this.familyA,this.familyB,this.row,this.waitA);
  final String familyA,familyB;final Map<String,Object?> row;final Future<void> waitA;
  final listed=<String>[],released=<String>[];
  Future<List<Map<String,Object?>>> detachedOwners(String f) async {
    listed.add(f);if(f==familyA){await waitA;return [];}
    return f==familyB?[row]:[];
  }
  Future<int> releaseDetached(String owner,String f) async {released.add(f);return 1;}
}
void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  test('activity-only candidate is not a close ACK for its separate SQLite worker',() async {
    final root=await Directory.systemTemp.createTemp('orphan-activity-review-');
    final path='${root.path}/standalone_reports.db';
    const owner='review-activity';
    final factory=createDatabaseFactoryFfi(isolatePortServer:OwnerHelperPortServer(owner));
    final primary=await factory.openDatabase(path);
    await primary.execute('CREATE TABLE t(v INTEGER)');await primary.close();
    // Models PlateGroupSql's independent sqlite3 worker; the ordinary helper is alive but has no handle.
    final secondary=sqlite.sqlite3.open(path,mode:sqlite.OpenMode.readOnly);
    final original=OrphanDbRecovery.source;
    final source=Source({'owner':owner,'handles':<int>[],'provable':true});
    OrphanDbRecovery.source=source;
    try{
      expect(secondary.select('SELECT COUNT(*) FROM t').single.values.single,0);
      final result=await OrphanDbRecovery.reclaim(path);
      print('REPRO activity secondary still queryable=${secondary.select('SELECT COUNT(*) FROM t').isNotEmpty}; reclaim=$result; released=${source.released.length}');
      expect(source.released,isEmpty,reason:'pinging the regular helper does not close the separate activity worker');
    }finally{OrphanDbRecovery.source=original;secondary.close();await root.delete(recursive:true);}
  });
  test('simultaneous engine isolates must share one process-wide reclaim attempt',() async {
    final root=await Directory.systemTemp.createTemp('orphan-engines-review-');
    final path='${root.path}/standalone_reports.db';// FFI keeps one helper per root isolate; reuse its registered owner from the first test.
    const owner='review-activity';
    final factory=createDatabaseFactoryFfi(isolatePortServer:OwnerHelperPortServer(owner));
    final db=await factory.openDatabase(path);
    await db.execute('CREATE TABLE t(v INTEGER)');
    final id=(db as SqfliteDatabase).id!;
    final rpc=ReceivePort(), replies=ReceivePort();
    final starts=<SendPort>[], results=<bool>[];
    final ready=Completer<void>(),finished=Completer<void>();
    var lists=0,releases=0,released=false;Timer? flushTimer;
    final waiting=<SendPort>[];
    void flush(){for(final p in waiting){p.send([{'owner':owner,'handles':[id],'provable':true}]);}waiting.clear();}
    final rpcSub=rpc.listen((raw){final a=raw as List;final p=a[0] as SendPort;
      if(a[1]=='list'){
        lists++;
        if(released){p.send(<Object>[]);}else{
          waiting.add(p);flushTimer??=Timer(const Duration(seconds:1),flush);
          if(waiting.length==2){flushTimer!.cancel();flush();}
        }
      }else{releases++;final count=released?0:1;released=true;p.send(count);}
    });
    final replySub=replies.listen((raw){final a=raw as List;if(a[0]=='ready'){
      starts.add(a[1] as SendPort);if(starts.length==2)ready.complete();
    }else{results.add(a[1] as bool);if(results.length==2)finished.complete();}});
    try{
      await Isolate.spawn(actor,[replies.sendPort,rpc.sendPort,path]);
      await Isolate.spawn(actor,[replies.sendPort,rpc.sendPort,path]);
      await ready.future.timeout(const Duration(seconds:10));
      for(final p in starts){p.send(true);}
      await finished.future.timeout(const Duration(seconds:10));
      print('REPRO two engine isolates: detachedOwners calls=$lists, release calls=$releases, results=$results');
      expect(lists,1,reason:'a Dart static Future is isolate-local, not process-wide');
      expect(releases,1);
    }finally{
      flushTimer?.cancel();await rpcSub.cancel();await replySub.cancel();rpc.close();replies.close();
      try{await db.close();}catch(_){}await root.delete(recursive:true);
    }
  });

  test('an unrelated family attempt cannot swallow a recoverable family request',() async {
    final root=await Directory.systemTemp.createTemp('orphan-family-review-');
    final familyA='${root.path}/standalone_reports.db';
    final familyB='${root.path}/standalone_reports_demo.db';const owner='review-activity';
    final factory=createDatabaseFactoryFfi(isolatePortServer:OwnerHelperPortServer(owner));
    final db=await factory.openDatabase(familyB);
    await db.execute('CREATE TABLE t(v INTEGER)');
    await db.execute('BEGIN IMMEDIATE');await db.execute('INSERT INTO t VALUES(1)');
    final id=(db as SqfliteDatabase).id!;final wait=Completer<void>();
    final original=OrphanDbRecovery.source;
    final source=FamilySource(familyA,familyB,{'owner':owner,'handles':[id],'provable':true},wait.future);
    OrphanDbRecovery.source=source;
    try {
      final a=OrphanDbRecovery.reclaim(familyA);
      final b=OrphanDbRecovery.reclaim(familyB);
      wait.complete();
      final results=await Future.wait([a,b]);
      print('REPRO different families: lists=${source.listed.length}, releases=${source.released.length}, results=$results');
      expect(source.listed,contains(familyB),reason:'family B has a reclaimable orphan but was never checked');
      expect(results[1],isTrue);
    }finally {
      OrphanDbRecovery.source=original;
      try{await db.execute('ROLLBACK');await db.close();}catch(_){}
      await root.delete(recursive:true);
    }
  });
}
